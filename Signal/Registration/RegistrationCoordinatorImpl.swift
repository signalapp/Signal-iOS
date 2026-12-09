//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Contacts
import Foundation
import LibSignalClient
public import SignalServiceKit
import StoreKit

public protocol RegistrationCoordinatorLoaderDelegate: AnyObject {
    func clearPersistedMode(transaction: DBWriteTransaction)

    func savePendingChangeNumber(
        oldState: RegistrationCoordinatorLoaderImpl.Mode.ChangeNumberState,
        pniState: RegistrationCoordinatorLoaderImpl.Mode.ChangeNumberState.PendingPniState?,
        transaction: DBWriteTransaction,
    ) -> RegistrationCoordinatorLoaderImpl.Mode.ChangeNumberState
}

@MainActor
public class RegistrationCoordinatorImpl: RegistrationCoordinator {

    /// Only `RegistrationCoordinatorLoaderImpl` can create a nested `Mode` instance,
    /// so only it can create this class. If you want an instance, use `RegistrationCoordinatorLoaderImpl`.
    public init(
        mode: RegistrationCoordinatorLoaderImpl.Mode,
        loader: RegistrationCoordinatorLoaderDelegate,
        dependencies: RegistrationCoordinatorDependencies,
        logger: PrefixedLogger,
    ) {
        self._unsafeToModify_mode = mode
        self.kvStore = KeyValueStore(collection: "RegistrationCoordinator")
        self.loader = loader
        self.baseLogger = logger
        self.logger = logger
        self.deps = dependencies
    }

    // MARK: - Public API

    public func switchToSecondaryDeviceLinking() -> Bool {
        switch mode {
        case .registering:
            logger.info("User switched to secondary device linking")
            self.db.write { tx in
                self.wipePersistedState(tx)
            }
            return true
        case .reRegistering, .changingNumber:
            logger.warn("User can't switch to secondary device linking while \(mode)")
            return false
        }
    }

    public func exitRegistration() -> Bool {
        switch canExitRegistrationFlow() {
        case .notAllowed:
            logger.warn("User can't exit registration now")
            return false
        case .allowed(let shouldWipeState):
            logger.info("User exited registration; wiping state: \(shouldWipeState)")
            if shouldWipeState {
                // Wipe in progress state; presumably the user decided not
                // to proceed and should
                // a) not be sent here by default next app launch
                // b) start again from scratch if they do opt to return
                self.db.write { tx in
                    self.wipePersistedState(tx)
                }
            }
            return true
        }
    }

    public func canChangeNumber() -> ChangeNumberAllowedResult {
        let waitingPeriodInSeconds = deps.remoteConfigManager.currentConfig().postRegistrationChangeNumberWaitingPeriodInSeconds
        let registrationDate = deps.db.read { tx in
            deps.tsAccountManager.registrationDate(tx: tx)
        }

        guard let registrationDate else {
            logger.error("User missing registration date")
            return .success
        }

        let timeSinceRegistration = deps.dateProvider().timeIntervalSince(registrationDate)
        if timeSinceRegistration > waitingPeriodInSeconds {
            return .success
        }
        let retryAfterTimeout = waitingPeriodInSeconds - timeSinceRegistration
        logger.info("User can't change number yet; \(retryAfterTimeout)s remaining")
        return .retryAfter(retryAfterTimeout)
    }

    public func nextStep() async -> RegistrationStep {
        let result: RegistrationStep
        do {
            result = try await _nextStep()
        } catch {
            Logger.warn("\(error)")
            result = .showError(error)
        }
        _ = logStep(result)
        return result
    }

    private func _nextStep() async throws -> RegistrationStep {
        try deps.appExpiry.checkExpiration(now: deps.dateProvider())
        // Always start by restoring state.
        await restoreStateIfNeeded()
        return try await nextStep(pathway: getPathway())
    }

    private func logStep(_ step: RegistrationStep) -> RegistrationStep {
        logger.info("[Step] \(step)")
        return step
    }

    public func continueFromSplash() {
        logger.info("")

        db.write { tx in
            self.updatePersistedState(tx) {
                $0.hasShownSplash = true
            }
        }
    }

    public func requestPermissions() -> Guarantee<RegistrationStep> {
        logger.info("")

        return Guarantee.wrapAsync { @MainActor in
            // Notifications first, then contacts if needed.
            await self.deps.pushRegistrationManager.registerUserNotificationSettings()
            await self.deps.contactsStore.requestContactsAuthorization()
            self.inMemoryState.needsSomePermissions = false
            return await self.nextStep()
        }
    }

    public func registerWithoutNumber() {
        logger.info("")
        if case .manualRestore = persistedState.restoreMode {
            setSignalLoginState(.logIn(aci: nil, aep: nil, lastAttemptError: nil))
            return
        }
        setSignalLoginState(.splash(initialSelection: .purchaseLogin))
    }

    public func submitProspectiveChangeNumberE164(_ e164: E164) {
        logger.info("")
        self.inMemoryState.changeNumberProspectiveE164 = e164
    }

    public func submitE164(_ e164: E164) {
        logger.info("")

        let pathway = getPathway()
        db.write { tx in
            updatePersistedState(tx) {
                $0.e164 = e164
            }
            switch pathway {
            case .session(let session):
                guard session.e164 == e164 else {
                    resetSession(tx)
                    return
                }
                if
                    let sessionState = self.persistedState.sessionState,
                    sessionState.sessionId == session.id
                {
                    switch sessionState.initialCodeRequestState {
                    case
                        .smsTransportFailed,
                        .transientProviderFailure,
                        .permanentProviderFailure,
                        .failedToRequest,
                        .exhaustedCodeAttempts:
                        // Reset state so we try again.
                        self.updatePersistedSessionState(session: session, tx) {
                            $0.initialCodeRequestState = .neverRequested
                        }
                    case .requested, .neverRequested:
                        break
                    }
                }
            case
                .opening,
                .quickRestore,
                .manualRestore,
                .svrAuthCredential,
                .svrAuthCredentialCandidates,
                .registrationRecoveryPassword,
                .signalLogin,
                .profileSetup:
                break
            }
        }
        inMemoryState.hasEnteredE164 = true
    }

    public func requestChangeE164() {
        logger.info("")
        db.write { tx in
            updatePersistedState(tx) {
                $0.e164 = nil
            }
            // Reset the session; it is e164 dependent.
            resetSession(tx)
            // Reload auth credential candidates; we might not have
            // had a credential for the old e164 but might have one for
            // the new e164!
            loadSVRAuthCredentialCandidates(tx)
        }
        inMemoryState.hasEnteredE164 = false
        inMemoryState.changeNumberProspectiveE164 = nil
    }

    public func requestSMSCode() {
        logger.info("")
        switch getPathway() {
        case
            .opening,
            .quickRestore,
            .manualRestore,
            .registrationRecoveryPassword,
            .svrAuthCredential,
            .svrAuthCredentialCandidates,
            .signalLogin,
            .profileSetup:
            owsFailBeta("Shouldn't be resending SMS from non session paths.")
        case .session:
            inMemoryState.pendingCodeTransport = .sms
        }
    }

    public func requestVoiceCode() {
        logger.info("")
        switch getPathway() {
        case
            .opening,
            .quickRestore,
            .manualRestore,
            .registrationRecoveryPassword,
            .svrAuthCredential,
            .svrAuthCredentialCandidates,
            .signalLogin,
            .profileSetup:
            owsFailBeta("Shouldn't be sending voice code from non session paths.")
        case .session:
            inMemoryState.pendingCodeTransport = .voice
        }
    }

    public func submitVerificationCode(_ code: String) -> Guarantee<RegistrationStep> {
        logger.info("")
        switch getPathway() {
        case
            .opening,
            .quickRestore,
            .manualRestore,
            .registrationRecoveryPassword,
            .svrAuthCredential,
            .svrAuthCredentialCandidates,
            .signalLogin,
            .profileSetup:
            owsFailBeta("Shouldn't be submitting verification code from non session paths.")
            return Guarantee.wrapAsync { await self.nextStep() }
        case .session(let session):
            return Guarantee.wrapAsync { await self.submitSessionCode(session: session, code: code) }
        }
    }

    public func declineRestore() {
        updateRestoreMethod(.backupRestore(.declined))
    }

    private func updateRestoreMethod(_ restoreMethod: RegistrationTransferOrRestoreMethod) {
        deps.db.write { tx in
            _updateRestoreMethod(restoreMethod, tx: tx)
        }
    }

    /// Note: This method does _not_ report the restore method back to the old device.
    /// This is due to the fact we either lack the necessary information (e.g. - device transfer info)
    /// and/or the user hasn't fully committed to the restore method yet (e.g. - they hit cancel on restore from
    /// backup and choose device transfer instead).
    private func _updateRestoreMethod(_ restoreMethod: RegistrationTransferOrRestoreMethod, tx: DBWriteTransaction) {
        logger.info("User chose restore method: \(restoreMethod)")

        inMemoryState.needsToAskForDeviceTransfer = false
        let hasDeclinedTransfer: Bool
        switch restoreMethod {
        case .deviceTransfer:
            hasDeclinedTransfer = false
        case .backupRestore:
            hasDeclinedTransfer = true
        }
        updatePersistedState(tx) {
            $0.hasDeclinedTransfer = hasDeclinedTransfer
            setRestoreMethod(restoreMethod, onPersistedState: &$0, inMemoryState: &inMemoryState)
        }
    }

    private func setRestoreMethod(
        _ restoreMethod: RegistrationTransferOrRestoreMethod,
        onPersistedState persistedState: inout PersistedState,
        inMemoryState: inout InMemoryState,
    ) {
        switch restoreMethod {
        case .backupRestore(.declined):
            inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = true
            persistedState.restoreMethod = .declined
        case .deviceTransfer:
            persistedState.restoreMethod = .deviceTransfer
        case .backupRestore(.remote):
            persistedState.restoreMethod = .remoteBackup
        case .backupRestore(.local(let fileUrl)):
            persistedState.localFileBackupURLBookmarkData = try? deps.securityScopedBookmarkAccess.bookmarkDataForURL(fileUrl)
            persistedState.restoreMethod = .localBackup
        }
    }

    public func updateAccountEntropyPool(_ accountEntropyPool: SignalServiceKit.AccountEntropyPool) {
        logger.info("User provided a recovery key [\(accountEntropyPool.getLoggingKey())]")

        inMemoryState.accountEntropyPool = accountEntropyPool
        inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = false
        inMemoryState.askForPinDuringReregistration = false

        // If the master key has already been restored from SVR, this can mean two things
        // 1) The user has gone through the basic restore flow that may ask for the PIN before prompting
        //    the restore method.
        // 2) The user previously entered an AEP, but attempting to use the AEP derived master key resulted
        //    in a RRP failure from the server, which usually means a prior registration rotated the
        //    AEP and/or the MasterKey. In this case, we'll restore the MasterKey from SVR and won't overwrite
        //    the value with any further AEP derived keys. This should be fine in regular use since SVR
        //    should always contain the most recent MasterKey, and, in the case of reglock, the most recent
        //    reglock token.
        if !persistedState.hasRestoredFromSVR {
            deps.db.write { tx in
                updateMasterKeyAndLocalState(masterKey: accountEntropyPool.getMasterKey(), tx: tx)
            }
        }
    }

    public func restoreFromRegistrationMessage(message: RegistrationProvisioningMessage) {
        logger.info(
            "Received registration message from old device."
                + " platform: \(message.platform),"
                + " tier: \(message.tier.map { "\($0)" } ?? "none"),"
                + " hasPin: \(message.pin != nil),"
                + " capabilities: \(message.capabilites.map(\.rawValue))",
        )

        inMemoryState.registrationMessage = message
    }

    private func exportStateFromRegistrationMessage(_ message: RegistrationProvisioningMessage, tx: DBWriteTransaction) {
        switch message.accountType {
        case .phoneNumberfull(let phoneNumberState):
            inMemoryState.accountEntropyPool = message.accountEntropyPool
            inMemoryState.pinFromUser = message.pin
            inMemoryState.pinFromDisk = message.pin
            inMemoryState.askForPinDuringReregistration = false
            updatePersistedState(tx) {
                $0.e164 = phoneNumberState.phoneNumber
            }
            updateMasterKeyAndLocalState(masterKey: message.accountEntropyPool.getMasterKey(), tx: tx)
        case .phoneNumberless:
            updatePersistedState(tx) {
                setSignalLoginState(.reRegister(InMemorySignalLoginState.ReRegisterState(
                    aci: message.aci,
                    aep: message.accountEntropyPool,
                )), alsoUpdating: &$0)
            }
        }
    }

    public func submitCaptcha(_ token: String) -> Guarantee<RegistrationStep> {
        logger.info("")
        switch getPathway() {
        case
            .opening,
            .quickRestore,
            .manualRestore,
            .registrationRecoveryPassword,
            .svrAuthCredential,
            .svrAuthCredentialCandidates,
            .signalLogin,
            .profileSetup:
            owsFailBeta("Shouldn't be submitting captcha from non session paths.")
            return Guarantee.wrapAsync { await self.nextStep() }
        case .session(let session):
            return Guarantee.wrapAsync { () async -> RegistrationStep in
                do {
                    return try await self.submit(challengeFulfillment: .captcha(token), for: session)
                } catch {
                    return .showError(error)
                }
            }
        }
    }

    public func setHasOldDevice(_ hasOldDevice: Bool) {
        logger.info("User reported having their old device: \(hasOldDevice)")

        deps.db.write { tx in
            updatePersistedState(tx) {
                $0.hasShownSplash = true
                $0.restoreMode = hasOldDevice ? .quickRestore : .manualRestore
            }
        }
    }

    public func setPINCodeForConfirmation(_ blob: RegistrationPinConfirmationBlob) {
        logger.info("")
        inMemoryState.unconfirmedPinBlob = blob
    }

    public func resetUnconfirmedPINCode() {
        logger.info("")
        inMemoryState.unconfirmedPinBlob = nil
    }

    public func submitPINCode(_ code: String) -> Guarantee<RegistrationStep> {
        logger.info("")
        switch getPathway() {
        case .registrationRecoveryPassword:
            if
                let pinFromDisk = inMemoryState.pinFromDisk,
                pinFromDisk != code
            {
                let numberOfWrongGuesses = persistedState.numLocalPinGuesses + 1
                db.write { tx in
                    updatePersistedState(tx) {
                        $0.numLocalPinGuesses = numberOfWrongGuesses
                    }
                }
                if numberOfWrongGuesses >= Constants.maxLocalPINGuesses {
                    // "Skip" PIN entry, which will make us stop trying to register via registration
                    // recovery password.
                    db.write { tx in
                        updatePersistedState(tx) {
                            $0.hasSkippedPinEntry = true
                        }
                        switch self.mode {
                        case .changingNumber:
                            break
                        case .registering, .reRegistering:
                            deps.ows2FAManager.clearLocalPinCode(tx)
                        }
                    }
                    inMemoryState.pinFromUser = nil
                    inMemoryState.pinFromDisk = nil
                    self.wipeInMemoryStateToPreventSVRPathAttempts()
                    return .value(logStep(.pinAttemptsExhaustedWithoutReglock(
                        .init(mode: .restoringRegistrationRecoveryPassword),
                    )))
                } else {
                    let remainingAttempts = Constants.maxLocalPINGuesses - numberOfWrongGuesses
                    return .value(logStep(.pinEntry(RegistrationPinState(
                        operation: .enteringExistingPin(
                            skippability: .canSkip,
                            remainingAttempts: remainingAttempts,
                        ),
                        error: .wrongPin(wrongPin: code),
                        contactSupportMode: contactSupportRegistrationPINMode(),
                        exitConfiguration: pinCodeEntryExitConfiguration(),
                    ))))
                }
            }
        case .opening, .quickRestore, .manualRestore, .svrAuthCredential, .svrAuthCredentialCandidates, .signalLogin, .profileSetup, .session:
            // We aren't checking against any local state, rely on the request.
            break
        }
        self.inMemoryState.pinFromUser = code
        // Individual pathway's steps should handle whatever needs to be done with the pin,
        // depending on the current pathway.
        return Guarantee.wrapAsync { await self.nextStep() }
    }

    public func skipPINCode() {
        logger.info("")
        let shouldGiveUpTryingToRestoreWithSVR: Bool = {
            switch getPathway() {
            case
                .opening,
                .quickRestore,
                .manualRestore,
                .registrationRecoveryPassword,
                .svrAuthCredential,
                .svrAuthCredentialCandidates,
                .signalLogin,
                .session:
                return false
            case .profileSetup:
                return true
            }
        }()
        db.write { tx in
            updatePersistedState(tx) {
                $0.hasSkippedPinEntry = true
                if shouldGiveUpTryingToRestoreWithSVR {
                    $0.hasGivenUpTryingToRestoreWithSVR = true
                }
            }
            switch self.mode {
            case .changingNumber:
                break
            case .registering, .reRegistering:
                deps.ows2FAManager.clearLocalPinCode(tx)
            }
        }
        inMemoryState.pinFromUser = nil
        self.wipeInMemoryStateToPreventSVRPathAttempts()
    }

    public func skipAndCreateNewPINCode() {
        logger.info("")
        switch getPathway() {
        case
            .opening,
            .quickRestore,
            .manualRestore,
            .registrationRecoveryPassword,
            .svrAuthCredentialCandidates,
            .signalLogin,
            .session:
            logger.error("Invalid state from which to skip!")
            return
        case
            .svrAuthCredential,
            .profileSetup:
            break
        }
        db.write { tx in
            updatePersistedState(tx) {
                // We are NOT skipping PIN entry; just restoring, which
                // means we will create a new PIN.
                $0.hasSkippedPinEntry = false
                $0.hasGivenUpTryingToRestoreWithSVR = true
            }
            switch self.mode {
            case .changingNumber:
                break
            case .registering, .reRegistering:
                deps.ows2FAManager.clearLocalPinCode(tx)
            }
        }
        inMemoryState.pinFromUser = nil
        self.wipeInMemoryStateToPreventSVRPathAttempts()
    }

    public func resetRestoreMode() {
        logger.info("User reset their restore mode")

        inMemoryState.registrationMessage = nil
        inMemoryState.accountEntropyPool = nil
        inMemoryState.askForPinDuringReregistration = true
        deps.db.write { tx in
            self.updatePersistedState(tx) {
                $0.shouldSkipRegistrationSplash = false
                $0.hasShownSplash = false
                $0.restoreMode = nil
            }
        }
        resetRestoreMethodChoice()
    }

    public func cancelRecoveryKeyEntry() {
        logger.info("User cancelled recovery key entry")

        inMemoryState.accountEntropyPool = nil
        resetRestoreMethodChoice()
    }

    public func resetRestoreMethodChoice() {
        logger.info("User reset their restore method choice")

        inMemoryState.needsToAskForDeviceTransfer = true
        inMemoryState.restoreFromBackupProgressSink = nil
        deps.db.write { tx in
            updatePersistedState(tx) {
                $0.hasDeclinedTransfer = false
                $0.restoreMethod = nil
            }
        }
    }

    private func switchFromRecoveryKeyPathToSvrPath() {
        inMemoryState.askForPinDuringReregistration = true
        inMemoryState.regRecoveryPw = nil
        inMemoryState.reglockToken = nil
        db.write { tx in
            updatePersistedState(tx) {
                $0.restoreMode = nil
            }
        }
    }

    public func confirmRestoreFromBackup(
        progress: OWSSequentialProgressRootSink<BackupRestoreProgressPhase>,
        selectedBackup: RegistrationRestoreFromBackupConfirmationState.AvailableBackup,
    ) {
        inMemoryState.restoreFromBackupProgressSink = progress
        switch selectedBackup {
        case .local(let date):
            logger.info("User confirmed restoring from a local backup")
            inMemoryState.selectedLocalBackupDate = date
        case .remote(_, _, let tier):
            logger.info("User confirmed restoring from a remote backup. tier: \(tier)")
        }
    }

    private func restoreFromMessageBackup(
        type: PersistedState.RestoreMethod.BackupType,
        accountEntropyPool: SignalServiceKit.AccountEntropyPool,
        authedAccount: AuthedAccount.Explicit,
        progress: OWSSequentialProgressRootSink<BackupRestoreProgressPhase>?,
    ) async {
        logger.info("Restoring from a \(type) message backup [\(accountEntropyPool.getLoggingKey())]")

        return await _doBackupRestoreStep {
            let downloadProgress = progress?.child(for: .downloadingBackup).addChild(
                withLabel: "",
                unitCount: 100,
            )
            let importProgress = progress?.child(for: .importingBackup).addChild(
                withLabel: "",
                unitCount: 100,
            )

            let backupKey = MessageRootBackupKey(accountEntropyPool: accountEntropyPool, aci: authedAccount.aci)
            let fileUrl: URL
            switch type {
            case .local:
                guard let localFileBackupBookmarkData = persistedState.localFileBackupURLBookmarkData else {
                    throw LocalFileBackupError.unableToAccessLocalFile(.missing)
                }

                var isStale = false
                var localFileBackupRootURL: URL
                do {
                    localFileBackupRootURL = try deps.securityScopedBookmarkAccess.urlForBookmarkData(
                        localFileBackupBookmarkData,
                        isStale: &isStale,
                    )
                } catch NSFileProviderError.noSuchItem {
                    throw LocalFileBackupError.unableToAccessLocalFile(.missing)
                } catch {
                    throw OWSAssertionError("Unable to resolve bookmark data: \(error)")
                }

                if isStale {
                    throw LocalFileBackupError.unableToAccessLocalFile(.stale)
                }

                let hasAccess = deps.securityScopedBookmarkAccess.startAccessToSecurityScopedBookmark(url: localFileBackupRootURL)
                guard hasAccess else {
                    throw LocalFileBackupError.unableToAccessLocalFile(.noAccess)
                }

                defer { deps.securityScopedBookmarkAccess.stopAccessToSecurityScopedBookmark(url: localFileBackupRootURL) }

                let contents = try FileManager.default.contentsOfDirectory(
                    at: localFileBackupRootURL,
                    includingPropertiesForKeys: [.isDirectoryKey],
                )

                let backupDirectories = contents
                    .filter { $0.lastPathComponent.hasPrefix(LocalFileBackupManager.FileStructure.backupDirectoryPrefix) }
                    .sorted { $0.lastPathComponent > $1.lastPathComponent }

                guard !backupDirectories.isEmpty else {
                    throw LocalFileBackupError.unableToAccessLocalFile(.missing)
                }

                let chosenBackup: URL
                if
                    let selectedDate = inMemoryState.selectedLocalBackupDate,
                    let match = backupDirectories.first(where: {
                        LocalFileBackupManager.FileStructure.date(fromBackupDirectoryName: $0.lastPathComponent) == selectedDate
                    })
                {
                    self.logger.info("Found the local backup the user selected of \(backupDirectories.count) on disk")
                    chosenBackup = match
                } else {
                    // Either nothing was selected, or what was selected is gone.
                    self.logger.info(
                        "Falling back to the newest of \(backupDirectories.count) local backups."
                            + " hadSelection: \(self.inMemoryState.selectedLocalBackupDate != nil)",
                    )
                    chosenBackup = backupDirectories[0]
                }

                fileUrl = chosenBackup.appendingPathComponent(LocalFileBackupManager.FileStructure.backupFile.rawValue)

                // Recover the original backup ID from the metadata file.
                let recoveredBackupId = try self.deps.localFileBackupManager.verifyVersionAndReadBackupId(
                    fromBackupDirectory: chosenBackup,
                    backupKey: backupKey.backupKey,
                )

                if recoveredBackupId != backupKey.backupId {
                    throw LocalFileBackupError.mismatchedACIAndRecoveryKey
                }

                downloadProgress?.addSource(withLabel: "", unitCount: 1).complete()
                // The recovery key has been derived, the backup file has been sourced,
                // so this is the last possible point before we commit to importing the backup.
                // At this point, persist the recovery key so if the app restarts after this point
                // we remember the key that was used during restore.
                await self.db.awaitableWrite { tx in
                    self.updatePersistedState(tx) {
                        $0.backupKeyAccountEntropyPool = accountEntropyPool
                    }
                }

                try await self.deps.backupArchiveManager.importEncryptedBackup(
                    fileUrl: fileUrl,
                    localIdentifiers: authedAccount.localIdentifiers,
                    isPrimaryDevice: true,
                    source: .local(backupKey: backupKey.backupKey, backupId: recoveredBackupId),
                    progress: importProgress,
                    logger: self.logger,
                )

                await self.db.awaitableWrite { tx in
                    self.deps.localFileBackupManager.setShouldPromptUserToEnableLocalBackups(tx: tx)
                }
                return
            case .remote:
                let backupServiceAuth = try await self.fetchBackupServiceAuth(
                    accountEntropyPool: accountEntropyPool,
                    authedAccount: authedAccount,
                )
                fileUrl = try await self.deps.backupArchiveManager.downloadEncryptedBackup(
                    backupAuth: backupServiceAuth,
                    progress: downloadProgress,
                    logger: self.logger,
                )
            }

            // The recovery key has been derived, the backup file has been sourced,
            // so this is the last possible point before we commit to importing the backup.
            // At this point, persist the recovery key so if the app restarts after this point
            // we remember the key that was used during restore.
            await self.db.awaitableWrite { tx in
                self.updatePersistedState(tx) {
                    $0.backupKeyAccountEntropyPool = accountEntropyPool
                }
            }

            let nonceSource: BackupImportSource.NonceMetadataSource
            if let lastBackupForwardSecrecyToken = self.inMemoryState.registrationMessage?.lastBackupForwardSecrecyToken {
                nonceSource = .provisioningMessage(lastBackupForwardSecrecyToken)
                if let nextBackupSecretData = self.inMemoryState.registrationMessage?.nextBackupSecretData {
                    // Set the next secret metadata immediately; we won't use
                    // it until we next create a backup and it will ensure that
                    // when we do, this previous backup remains decryptable
                    // if that next backups fails at the upload to cdn step.
                    // It is ok if the restore process fails after this point,
                    // either we try again and overwrite this, or we skip
                    // and then the next time we make a backup we still use
                    // this key which is at worst as good as a random starting point.
                    await self.db.awaitableWrite { tx in
                        self.deps.backupNonceStore.setNextSecretMetadata(
                            nextBackupSecretData,
                            for: backupKey,
                            tx: tx,
                        )
                    }
                }
            } else if let metadataHeader = self.inMemoryState.backupMetadataHeader {
                nonceSource = .svrB(header: metadataHeader, auth: authedAccount.chatServiceAuth)
            } else {
                self.logger.info("Missing metadata header; refetching from cdn")
                let backupServiceAuth = try await self.fetchBackupServiceAuth(
                    accountEntropyPool: accountEntropyPool,
                    authedAccount: authedAccount,
                )
                let metadataHeader = try await self.deps.backupArchiveManager.backupCdnInfo(
                    backupAuth: backupServiceAuth,
                    logger: self.logger,
                ).metadataHeader
                self.inMemoryState.backupMetadataHeader = metadataHeader
                nonceSource = .svrB(header: metadataHeader, auth: authedAccount.chatServiceAuth)
            }

            try await self.deps.backupArchiveManager.importEncryptedBackup(
                fileUrl: fileUrl,
                localIdentifiers: authedAccount.localIdentifiers,
                isPrimaryDevice: true,
                source: .remote(key: backupKey, nonceSource: nonceSource),
                progress: importProgress,
                logger: self.logger,
            )
        }
    }

    private func finalizeRestoreFromMessageBackup() async {
        logger.info("Finalizing the backup import")
        return await _doBackupRestoreStep {
            await self.deps.backupArchiveManager.finalizeBackupImport(progress: nil)
        }
    }

    private func _doBackupRestoreStep(
        _ block: @MainActor () async throws -> Void,
    ) async {
        do {
            try await block()

            self.inMemoryState.backupRestoreState = self.db.read { tx in
                self.deps.backupArchiveManager.backupRestoreState(tx: tx)
            }
            switch self.inMemoryState.backupRestoreState {
            case .none, .unfinalized:
                throw OWSAssertionError("Hasn't restored despite no thrown error!")
            case .finalized:
                logger.info("Finished restore")
                return
            }
        } catch {
            let errorType = self.deps.registrationBackupErrorPresenter.mapToRegistrationError(error: error)
            logger.error("Backup restore failed: \(errorType) (\(error))")

            let result = await self.deps.registrationBackupErrorPresenter.presentError(
                error: errorType,
                isQuickRestore: false,
            )
            logger.info("User chose \(result.map { "\($0)" } ?? "nothing") after the backup restore failed")

            switch result {
            case .restartQuickRestore, .none:
                owsFailDebug("Invalid option returned from handlinge of registration error.")
                fallthrough
            case .rateLimited:
                // Can't currently restore, so show an error and return to the restore confirm screen
                inMemoryState.restoreFromBackupProgressSink = nil
                return
            case .incorrectRecoveryKey, .skipRestore, .fallbackFromRecoveryKey:
                // By this point, it's really too late to do anything but skip the backup and continue
                logger.warn("Giving up on the backup restore; continuing without it")
                await db.awaitableWrite { tx in
                    updatePersistedState(tx) {
                        $0.restoreMethod = .declined
                        $0.backupKeyAccountEntropyPool = nil
                    }
                }
                return
            case .tryAgain:
                // retry the backup restore
                logger.info("Retrying the backup restore")
                return await _doBackupRestoreStep(block)
            }
        }
    }

    public func setPhoneNumberDiscoverability(_ phoneNumberDiscoverability: PhoneNumberDiscoverability) {
        logger.info("User chose phone number discoverability: \(phoneNumberDiscoverability)")

        let authedAccount = _authedAccount(
            accountIdentity: persistedState.accountIdentity.owsFailUnwrap("must exist"),
            accountState: persistedState.accountState,
        )

        updatePhoneNumberDiscoverability(phoneNumberDiscoverability, authedAccount: authedAccount)
    }

    public func setProfileInfo(
        givenName: OWSUserProfile.NameComponent,
        familyName: OWSUserProfile.NameComponent?,
        avatarData: Data?,
        phoneNumberDiscoverability: PhoneNumberDiscoverability?,
    ) {
        // Deliberately logs only the shape of the profile, not its contents.
        logger.info(
            "User set their profile info."
                + " hasFamilyName: \(familyName != nil),"
                + " hasAvatar: \(avatarData != nil),"
                + " discoverability: \(phoneNumberDiscoverability.map { $0.isDiscoverable ? "on" : "off" } ?? "none")",
        )

        let authedAccount = _authedAccount(
            accountIdentity: persistedState.accountIdentity.owsFailUnwrap("must exist"),
            accountState: persistedState.accountState,
        )

        inMemoryState.pendingProfileInfo = (givenName: givenName, familyName: familyName, avatarData: avatarData)

        if let phoneNumberDiscoverability {
            updatePhoneNumberDiscoverability(phoneNumberDiscoverability, authedAccount: authedAccount)
        }
    }

    public func acknowledgeReglockTimeout() -> AcknowledgeReglockResult {
        switch reglockTimeoutAcknowledgeAction {
        case .resetPhoneNumber:
            logger.info("Acknowledged reglock timeout; restarting registration")
            db.write { transaction in
                self.resetSession(transaction)
                self.updatePersistedState(transaction) { $0.e164 = nil }
            }
            return .restartRegistration(Guarantee.wrapAsync { await self.nextStep() })
        case .close:
            logger.info("Acknowledged reglock timeout; exiting registration")
            guard exitRegistration() else {
                return .cannotExit
            }
            return .exitRegistration
        case .none:
            logger.warn("Acknowledged reglock timeout, but there's nowhere to go")
            return .cannotExit
        }
    }

    // MARK: - Internal

    typealias Mode = RegistrationCoordinatorLoaderImpl.Mode

    /// Does not change from one mode to another in the course of registration; you must finish a registration for a mode
    /// before registering in a different mode. (The metadata within a mode may change, e.g. changingNumber has state
    /// that changes as operations are completed. These updates go through RegistrationCoordinatorLoader.)
    /// Persisted on RegistrationCoordinatorLoader.
    private var mode: Mode { return _unsafeToModify_mode }

    private var _unsafeToModify_mode: Mode

    private let loader: RegistrationCoordinatorLoaderDelegate
    private let deps: RegistrationCoordinatorDependencies
    private let kvStore: KeyValueStore

    public private(set) var logger: PrefixedLogger
    private let baseLogger: PrefixedLogger

    public var securityScopedBookmarkAccess: SecurityScopedBookmarkAccess { deps.securityScopedBookmarkAccess }

    // Shortcuts for the commonly used ones.
    private var db: any DB { deps.db }

    private func autoRetryableAfter(_ error: any Error) -> TimeInterval? {
        if
            error.httpStatusCode == 429,
            let retryAfter = error.httpResponseHeaders?.retryAfterTimeInterval,
            retryAfter < Constants.autoRetryInterval
        {
            return retryAfter
        }
        return nil
    }

    // MARK: - In Memory State

    /// This is state that only exists for an in-memory registration attempt;
    /// it is wiped if the app is evicted from memory or registration is completed.
    private struct InMemoryState {
        var hasRestoredState = false

        var tsRegistrationState: TSRegistrationState?

        // Whether some system permissions (contacts, APNS) are needed.
        var needsSomePermissions = false

        // We persist the entered e164. But in addition we need to
        // know whether its been entered during this app launch; if it
        // hasn't we want to explicitly ask the user for it before
        // sending an SMS. But if we have (e.g. we asked for it to try
        // some SVR recovery that failed) we should auto-send an SMS if
        // we get to that step without asking again.
        var hasEnteredE164 = false

        var signalLoginProduct: StoreKit.Product?

        // When changing number, we ask the user to confirm old number and
        // enter the new number before confirming the new number.
        // This tracks that first check before the confirm.
        var changeNumberProspectiveE164: E164?

        var shouldRestoreSVRMasterKeyAfterRegistration = false
        var regRecoveryPw: RegistrationRecoveryPassword?
        var reglockToken: RegistrationLock?

        // candidate credentials, which may not
        // be valid, or may not correspond with the current e164.
        var svr2AuthCredentialCandidates: [SVR2AuthCredential]?
        var svrAuthCredential: SVRAuthCredential?

        // If we had SVR backups before registration even began.
        var didHaveSVRBackupsPriorToReg = false

        // We always require the user to enter the PIN
        // during the in memory app session even if we
        // have it on disk.
        // This is a way to double check they know the PIN.
        var pinFromUser: String?
        var pinFromDisk: String?
        var unconfirmedPinBlob: RegistrationPinConfirmationBlob?

        // State to track if we should prompt the user to enter their PIN
        // For the manual restore path, we will ask for AEP which means we
        // don't need the users PIN to restore the master key. Instead, after
        // registration prompt the user to create a new PIN.
        var askForPinDuringReregistration = true

        // When we try to register, if we get a response from the server
        // telling us device transfer is possible, we set this to true
        // so the user can explicitly opt out if desired and we retry.
        var needsToAskForDeviceTransfer = false

        var session: RegistrationSession?

        var signalLoginState: InMemorySignalLoginState?

        // If we try and resend a code (NOT the original SMS code automatically sent
        // at the start of every session), but hit a challenge, we write this var
        // so that when we complete the challenge we send the code right away.
        var pendingCodeTransport: Registration.CodeTransport?

        var hasSetUpPinAndReglock = false

        var backupMetadataHeader: BackupNonce.MetadataHeader?
        var restoreFromBackupProgressSink: OWSSequentialProgressRootSink<BackupRestoreProgressPhase>?
        var hasConfirmedRestoreFromBackup: Bool {
            restoreFromBackupProgressSink != nil
        }

        // OWS2FAManager state
        // If we are re-registering or changing number and
        // reglock was enabled, we should enable it again when done.
        var wasReglockEnabledBeforeStarting = false

        var pendingProfileInfo: (givenName: OWSUserProfile.NameComponent, familyName: OWSUserProfile.NameComponent?, avatarData: Data?)?

        // OWSIdentityManager state
        var existingAciIdentityKey: IdentityKeyPair?
        var existingPniIdentityKey: IdentityKeyPair?

        // TSAccountManager state
        var existingIsManualMessageFetchEnabled = false
        var phoneNumberDiscoverability: PhoneNumberDiscoverability?

        // OWSProfileManager state
        var existingProfileKey: Aes256Key?
        var allowUnrestrictedUD = false
        var hasProfileName = false

        // Message Backup state
        var backupRestoreState: BackupRestoreState = .none

        // Once we have our SVR master key locally,
        // we can restore profile info from storage service.
        var hasRestoredFromStorageService = false
        var hasSkippedRestoreFromStorageService = false

        /// Root key entered or generated during registration.  This value should be persisted at
        /// the end of registration
        var accountEntropyPool: SignalServiceKit.AccountEntropyPool?

        /// RegistrationProvisioningMessage provided by the device that scanned
        /// the displayed QR code
        var registrationMessage: RegistrationProvisioningMessage?

        /// Tracks the state of "username reclamation" following Storage Service
        /// restore during registration. See ``reclaimUsername()`` for
        /// more details.
        enum UsernameReclamationState {
            case localUsernameStateNotLoaded
            case localUsernameStateLoaded(Usernames.LocalUsernameState)
            case reclamationAttempted
        }

        var usernameReclamationState: UsernameReclamationState = .localUsernameStateNotLoaded

        var hasOpenedConnection = false

        /// The specific local backup the user chose to restore, when
        /// multiple backups exist at the picked location. If `nil`, the most
        /// recent backup is used.
        var selectedLocalBackupDate: Date?

        var numberOfRecoveryKeyTries: Int = 0
    }

    private var inMemoryState = InMemoryState()

    // MARK: - Persisted State

    /// This state is kept across launches of registration. Whatever is set
    /// here must be explicitly wiped between sessions if desired.
    /// Note: We don't persist RegistrationSession because RegistrationSessionManager
    /// handles that; we restore it to InMemoryState instead.
    /// Note: `mode` is kept separate; it has a different lifecycle than the rest
    /// of PersistedState even though it is also persisted to disk.
    struct PersistedState: Codable {
        var hasShownSplash = false
        var shouldSkipRegistrationSplash = false

        var restoreMode: RestoreMode?
        enum RestoreMode: String, Codable {
            case quickRestore
            case manualRestore
        }

        /// The e164 the user has entered for this attempt at registration.
        /// Initially the e164 in the UI may be pre-populated (e.g. in re-reg)
        /// but this value is not set until the user accepts it or enters their own value.
        var e164: E164?

        var deprecatedAciRegistrationId: UInt32?
        var deprecatedPniRegistrationId: UInt32?

        /// If we ever get a response from a server where we failed reglock,
        /// we know the e164 the request was for has reglock enabled.
        /// Note that so we always include the reglock token in requests.
        /// (Note that we can't blindly include it because if it wasn't enabled
        /// and we sent it up, that would enable reglock.)
        var e164WithKnownReglockEnabled: E164?

        /// How many times the user has tried making guesses against the PIN
        /// we have locally? This happens when we have a local SVR master key
        /// and want to confirm the user knows their PIN before using it to register.
        var numLocalPinGuesses: UInt = 0

        /// There are a few times we ask for the PIN that are skippable:
        ///
        /// * Registration recovery password path: we have your SVR master key locally, ask for PIN,
        ///   user skips, we stop trying to use the local master key and fall back to session-based
        ///   registration.
        ///
        /// * SVR Auth Credential path(s): we try and recover the SVR master secret from backups,
        ///   ask for PIN, user skips, we stop trying to recover the backup and fall back to
        ///   session-based registration.
        ///
        /// * Post-registration, if reglock was not enabled but there are SVR backups, we try and
        ///   recover them. If the user skips, we don't bother recovering.
        ///
        /// In a single flow, the user might hit more than one of these cases (and probably will;
        /// if they have SVR backups and skip in favor of session-based reg, we will see that
        /// they have backups post-registration). This skip applies to _all_ of these; if they
        /// skipped the PIN early on, we won't ask for it again for recovery purposes later.
        var hasSkippedPinEntry = false

        /// Have we given up trying to restore with SVR? This can happen if you blow through your
        /// PIN guesses or decide to give up before exhausting them.
        var hasGivenUpTryingToRestoreWithSVR = false

        /// Have we restored the pin form SVR already?  This serves as a hint to the registration
        /// flow that it doesn't need to fetch from SVR in the case of an error and can move on
        /// to alternate registration paths (e.g. falling back to session based registration)
        var hasRestoredFromSVR = false

        /// Restored SVR master key. This value will be used to restore a session and allow the user
        /// to register and recover storage service, but should never be persisted.  If this value is missing
        /// and `accountEntropyPool` is present, it can be used to derive an SVR master key for
        /// use in registration
        var recoveredSVRMasterKey: MasterKey? {
            set { deprecatedRecoveredSVRMasterKey = newValue.map(DeprecatedMasterKey.init(masterKey:)) }
            get { deprecatedRecoveredSVRMasterKey?.masterKey }
        }

        var deprecatedRecoveredSVRMasterKey: DeprecatedMasterKey?

        /// The AEP used to restore the backup, and the key that should be used for any remaining post-restore
        /// operations.  This key persisted in case the app quits in between a successful backup restore and the
        /// finalization of the restore (and registration).  The goal here is to prevent the possibility of a different
        /// AEP being entered by the user after a backup restore has already succeeded.
        var backupKeyAccountEntropyPool: SignalServiceKit.AccountEntropyPool? {
            set { deprecatedBackupKeyAccountEntropyPool = newValue.map(DeprecatedAccountEntropyPool.init(wrappedValue:)) }
            get { deprecatedBackupKeyAccountEntropyPool?.wrappedValue }
        }

        var deprecatedBackupKeyAccountEntropyPool: DeprecatedAccountEntropyPool?

        /// The AEP in use by the "live" account.
        ///
        /// The "live" AEP is the one active on the account (e.g., the one from
        /// which the RRP has been derived), and this is the one that continues to
        /// be used after completing registration. This AEP is distinct from the
        /// "backup" AEP (e.g., the one used to encrypt a particular backup).
        ///
        /// As of now, this is only used during the Signal Login purchase flow,
        /// where it is essential that we maintain the same AEP.
        var liveAccountEntropyPool: SignalServiceKit.AccountEntropyPool?

        struct SessionState: Codable {
            let sessionId: String

            enum InitialCodeRequestState: Codable {
                /// We have never requested a code and should request one when we can.
                case neverRequested
                /// We have already requested a code at least once; further requests
                /// are user driven and not automatic
                case requested
                /// We asked for a code but got some generic failure. User action needed.
                case failedToRequest
                /// We sent a code, but submission attempts were exhausted so we should
                /// send a new code on user input.
                case exhaustedCodeAttempts

                /// We requested an sms code, but transport failed.
                /// User action needed, by selecting another transport.
                case smsTransportFailed
                // A 3p provider failed to send a message,
                // either permanently or transiently.
                case permanentProviderFailure
                case transientProviderFailure
            }

            var initialCodeRequestState: InitialCodeRequestState = .neverRequested

            enum ReglockState: Codable, Equatable {
                /// No reglock known of preventing registration.
                case none

                /// We tried to register and got reglocked; we have to
                /// recover from SVR2 with the credential given.
                case reglocked(credential: SVRAuthCredential, expirationDate: Date)

                struct SVRAuthCredential: Codable, Equatable {
                    /// In a prior life, this object could contain either a KBS(SVR1) credential or an SVR2 credential.
                    /// For backwards compatibility, therefore, the SVR2 credential might be nil.
                    let svr2: SVR2AuthCredential?

                    private init(svr2: SVR2AuthCredential?) {
                        self.svr2 = svr2
                    }

                    init(svr2: SVR2AuthCredential) {
                        self.svr2 = svr2
                    }

#if TESTABLE_BUILD
                    static func testOnly(svr2: SVR2AuthCredential?) -> Self {
                        return .init(svr2: svr2)
                    }
#endif

                    init(from decoder: Decoder) throws {
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        self.svr2 = try container.decodeIfPresent(SVR2AuthCredential.self, forKey: .svr2)
                    }
                }

                /// We couldn't recover credentials from SVR (probably
                /// because PIN guesses were exhausted) and so waiting
                /// out the reglock is the only option.
                case waitingTimeout(expirationDate: Date)
            }

            var reglockState: ReglockState = .none

            enum PushChallengeState: Codable, Equatable {
                /// We've never requested a push challenge token.
                case notRequested
                /// We don't expect to receive a push challenge token, likely because the user disabled
                /// push notifications.
                case ineligible
                /// We are waiting to receive a push challenge token. Make sure to check the associated
                /// `requestedAt` date to see if it's been too long.
                case waitingForPush(requestedAt: Date)
                /// We've received a push challenge token that we haven't fulfilled.
                case unfulfilledPush(challengeToken: String)
                /// We've sucessfully submitted a push challenge token.
                case fulfilled
                case rejected
            }

            var pushChallengeState: PushChallengeState = .notRequested

            /// The number of times we have attempted to submit a verification code.
            var numVerificationCodeSubmissions: UInt = 0

            /// If non-nil, we created an account with the session but got rate limited
            /// and can retry at the provided time.
            var createAccountTimeout: Date?
        }

        var sessionState: SessionState?

        var signalLoginState: PersistedSignalLoginState?

        /// Once we get an account identity response from the server
        /// for registering, re-registering, or changing phone number,
        /// we remember it so we don't re-register when we quit the app
        /// before finishing post-registration steps.
        var accountIdentity: AccountIdentity?

        /// Assorted state from the atomic account creation request that must be
        /// persisted if we use `accountIdentity`.
        var accountState: AccountState?

        /// When we try and register, the server gives us an error if its possible
        /// to execute a device-to-device transfer. The user can decline; if they
        /// do, this will get set so we try force a re-register.
        /// Note if we are re-registering on the same primary device (based on mode),
        /// we ignore this field and always skip asking for device transfer.
        var hasDeclinedTransfer: Bool = false

        // The restore method selected by the user.
        var restoreMethod: RestoreMethod?

        enum RestoreMethod: Codable, Equatable {
            case remoteBackup
            case localBackup
            case deviceTransfer
            case declined

            enum BackupType {
                case remote
                case local
            }

            var backupType: BackupType? {
                switch self {
                case .remoteBackup: return .remote
                case .localBackup: return .local
                case .declined, .deviceTransfer: return nil
                }
            }

            var isBackup: Bool {
                switch self {
                case .localBackup, .remoteBackup: return true
                case .declined, .deviceTransfer: return false
                }
            }
        }

        /// Local file backup location, saved as a security scoped bookmark
        /// so we can access it across app launches.
        var localFileBackupURLBookmarkData: SecurityScopedBookmark?

        init() {}

        enum CodingKeys: String, CodingKey {
            case hasShownSplash
            case shouldSkipRegistrationSplash
            case e164
            case deprecatedAciRegistrationId = "aciRegistrationId"
            case deprecatedPniRegistrationId = "pniRegistrationId"
            case e164WithKnownReglockEnabled
            case numLocalPinGuesses
            case hasSkippedPinEntry
            // Legacy naming
            case hasGivenUpTryingToRestoreWithSVR = "hasGivenUpTryingToRestoreWithKBS"
            case hasRestoredFromSVR
            case sessionState
            case accountIdentity
            case hasDeclinedTransfer
            case restoreMethod
            case restoreMode
            case deprecatedRecoveredSVRMasterKey = "recoveredSVRMasterKey"
            case deprecatedBackupKeyAccountEntropyPool = "backupKeyAccountEntropyPool"
            case localFileBackupURLBookmarkData
            case signalLoginState
            case accountState
            case liveAccountEntropyPool
        }
    }

    private var _persistedState: PersistedState?
    private var persistedState: PersistedState { return _persistedState ?? PersistedState() }

    private func updatePersistedState(_ transaction: DBWriteTransaction, _ update: (inout PersistedState) -> Void) {
        var state: PersistedState = persistedState
        update(&state)
        self._persistedState = state
        self.kvStore.writeValueAsJSON(state, forKey: Constants.persistedStateKey, tx: transaction)
    }

    private func updatePersistedSessionState(
        session: RegistrationSession,
        _ transaction: DBWriteTransaction,
        _ update: (inout PersistedState.SessionState) -> Void,
    ) {
        updatePersistedState(transaction) {
            var sessionState = $0.sessionState ?? .init(sessionId: session.id)
            if sessionState.sessionId != session.id {
                self.resetSession(transaction)
                sessionState = .init(sessionId: session.id)
            }
            update(&sessionState)
            $0.sessionState = sessionState
        }
    }

    /// Once per in memory instantiation of this class, we need to do a few things:
    ///
    /// * Reload any persisted state from the key value store (from then on we can just use our
    ///   in memory copy because its internal to this class and therefore can't change on disk any other way)
    ///
    /// * Pull in any "in memory" state so we get a one-time snapshot of this state at the start of registration.
    ///   e.g. we ask KeyBackupService for any SVR data so we know whether to attempt registration
    ///   via registration recovery password (if present) or via SMS (if not).
    ///   We don't want to check this on the fly because if we went down the SMS path we'd eventually
    ///   recover our SVR data, but we'd want to stick to the SMS registration path and NOT revert to
    ///   the registration recovery password path, which would cause us to repeat work. So we only
    ///   grab a snapshot at the start and use that exclusively for state determination.
    private func restoreStateIfNeeded() async {
        if inMemoryState.hasRestoredState {
            return
        }

        // This is best effort; if we fail to parse the consequences will be a restarted
        // registration, which is recoverable by the user (but annoying because they have
        // to repeat some steps).
        _persistedState = db.read { tx in
            do {
                return try self.kvStore.fetchJSONAsValue(PersistedState.self, forKey: Constants.persistedStateKey, tx: tx)
            } catch {
                owsFailDebug("couldn't decode registration state: \(error)")
                return nil
            }
        }

        inMemoryState.signalLoginState = { () -> InMemorySignalLoginState? in
            if let persistedSignalLoginState = persistedState.signalLoginState {
                return InMemorySignalLoginState(persistedState: persistedSignalLoginState)
            }
            if case .reRegistering(.phoneNumberless(let aci)) = mode {
                return .logIn(aci: aci, aep: nil, lastAttemptError: nil)
            }
            return nil
        }()

        db.write { tx in
            loadProfileState(tx: tx)

            inMemoryState.existingProfileKey = deps.profileManager.localUserProfile(tx: tx)?.profileKey

            inMemoryState.existingAciIdentityKey = deps.identityManager.identityKeyPair(forIdentity: .aci, tx: tx)

            inMemoryState.existingPniIdentityKey = deps.identityManager.identityKeyPair(forIdentity: .pni, tx: tx)

            var initialMasterKey: MasterKey?
            if let aep = deps.accountKeyStore.getAccountEntropyPool(tx: tx) {
                inMemoryState.accountEntropyPool = aep
                initialMasterKey = aep.getMasterKey()
            }

            self.updateMasterKeyAndLocalState(masterKey: initialMasterKey, tx: tx)
            inMemoryState.tsRegistrationState = deps.tsAccountManager.registrationState(tx: tx)
            if let quickRestorePin = inMemoryState.registrationMessage?.pin {
                inMemoryState.pinFromDisk = quickRestorePin
                inMemoryState.pinFromUser = quickRestorePin
            } else {
                inMemoryState.pinFromDisk = deps.ows2FAManager.pinCode(tx)
            }

            loadSVRAuthCredentialCandidates(tx)
            inMemoryState.existingIsManualMessageFetchEnabled = deps.tsAccountManager.isManualMessageFetchEnabled(tx: tx)

            inMemoryState.allowUnrestrictedUD = deps.udManager.shouldAllowUnrestrictedAccessLocal(transaction: tx)

            inMemoryState.wasReglockEnabledBeforeStarting = deps.ows2FAManager.isReglockEnabled(tx)

            inMemoryState.backupRestoreState = deps.backupArchiveManager.backupRestoreState(tx: tx)
        }

        switch mode {
        case .reRegistering(let reregState):
            if let persistedE164 = persistedState.e164, let reregPhoneNumber = reregState.phoneNumber, reregPhoneNumber != persistedE164.stringValue {
                // This exists to catch a bug released in version 6.19, where
                // the phone number view controller would incorrectly inject a
                // leading 0 into phone numbers from certain national codes.
                // That new number would then be written to persisted state.
                // To recover these users, we wipe their entire persisted state
                // and restart registration from scratch with fresh state.
                db.write { tx in
                    self.resetSession(tx)
                    self.wipePersistedState(tx)
                }
                return await restoreStateIfNeeded()
            }
        case .registering, .changingNumber:
            break
        }

        await withTaskGroup { group in
            group.addTask { @MainActor in
                let session = await self.deps.sessionManager.restoreSession(logger: self.logger)
                self.db.write { tx in self.processSession(session, tx) }
            }
            group.addTask { @MainActor in
                let needsPermissions = await self.requiresSystemPermissions()
                self.inMemoryState.needsSomePermissions = needsPermissions
            }
            await group.waitForAll()
        }
        inMemoryState.hasRestoredState = true
    }

    /// Once registration is complete, we need to take our internal state and write it out to
    /// external classes so that the rest of the app has all our updated information.
    /// Once this is done, we can wipe the internal state of this class so that we get a fresh
    /// registration if we ever re-register while in the same app session.
    private func exportAndWipeState(
        accountState: AccountState?,
        aep: SignalServiceKit.AccountEntropyPool,
        authedAccount: AuthedAccount.Explicit,
    ) async {
        logger.info("")

        switch mode {
        case .registering:
            await self.finalize(
                accountState: accountState,
                aep: aep,
                authedAccount: authedAccount,
            ) { tx in
                /// For new registrations, we want to force-set some state.
                if self.persistedState.restoreMethod?.backupType == nil {
                    /// Read receipts should be on by default.
                    self.deps.receiptManager.setAreReadReceiptsEnabled(true, tx)
                    self.deps.receiptManager.setAreStoryViewedReceiptsEnabled(true, tx)

                    /// Enable the onboarding banner cards.
                    self.deps.experienceManager.enableAllGetStartedCards(tx)
                }
            }

        case .reRegistering:
            await finalize(
                accountState: accountState,
                aep: aep,
                authedAccount: authedAccount,
            )

        case .changingNumber:
            owsFail("must not call for change number")
        }
    }

    // Need this just to work around the structured concurrency friction with `Guarantee<T>?`
    func needsToRestoreBackup() -> Bool {
        switch inMemoryState.backupRestoreState {
        case .finalized:
            return false
        case .unfinalized:
            return true
        case .none:
            return persistedState.restoreMethod?.isBackup == true
        }
    }

    func restoreBackupIfNecessary(
        accountEntropyPool: SignalServiceKit.AccountEntropyPool,
        authedAccount: AuthedAccount.Explicit,
        progress: OWSSequentialProgressRootSink<BackupRestoreProgressPhase>?,
    ) async {
        switch inMemoryState.backupRestoreState {
        case .finalized:
            break
        case .unfinalized:
            // Unconditionally finalize
            return await finalizeRestoreFromMessageBackup()
        case .none:
            if let backupType = persistedState.restoreMethod?.backupType {
                return await restoreFromMessageBackup(
                    type: backupType,
                    accountEntropyPool: accountEntropyPool,
                    authedAccount: authedAccount,
                    progress: progress,
                )
            }
        }
    }

    private func finalize(
        accountState: AccountState?,
        aep: SignalServiceKit.AccountEntropyPool,
        authedAccount: AuthedAccount.Explicit,
        block: (DBWriteTransaction) -> Void = { _ in },
    ) async {
        await db.awaitableWrite { tx in
            if needsToScheduleRestoreFromSVRB() {
                deps.backupArchiveManager.scheduleRestoreFromSVRBBeforeNextExport(tx: tx)
            }

            // Persist the AEP. RegCoordinator manages all necessary side
            // effects, like updating Account Attributes and rotating the
            // Storage Service manifest.
            deps.accountKeyStore.setAccountEntropyPool(aep, tx: tx)

            block(tx)

            if authedAccount.localIdentifiers.hasPhoneNumber {
                // Regardless of whether or not we're going to use a PIN, we want to
                // reconcile all enclaves. If we are switching devices, the prior device
                // may have stored something, and we want to ensure we delete or update it.
                deps.svr.invalidateBackupAttemptForEveryEnclave(tx: tx)
            }

            deps.preKeyManager.resetOneTimePreKeyCheckTimestamp()
            deps.registrationStateChangeManager.didRegisterOrProvision(account: authedAccount, tx: tx)

            guard let accountState else {
                // New registrations don't set these values (accountState should always be
                // set), but existing registration attempts may need to persist them.
                deps.tsAccountManager.setRegistrationId(persistedState.deprecatedAciRegistrationId!, for: .aci, tx: tx)
                deps.tsAccountManager.setRegistrationId(persistedState.deprecatedPniRegistrationId!, for: .pni, tx: tx)
                return
            }

            let aciIdentity = accountState.aciIdentity
            deps.registrationIdentityManager.saveGeneratedIdentity(aciIdentity.asRegistrationIdentity, forIdentity: .aci, tx: tx)

            var pniIdentity = accountState.pniIdentity
            if !authedAccount.localIdentifiers.hasPhoneNumber {
                // When re-registering a numberless account, we provide an ephemeral PNI
                // identity that we throw away. This is where we throw it away.
                pniIdentity = nil
            }
            deps.registrationIdentityManager.saveGeneratedIdentity(pniIdentity?.asRegistrationIdentity, forIdentity: .pni, tx: tx)

            deps.tsAccountManager.setIsManualMessageFetchEnabled(accountState.fetchesMessages, tx: tx)
        }

        await deps.registrationWebSocketManager.releaseRestrictedWebSocket(isRegistered: true)

        do {
            // releaseRestrictedWebSocket needs to be called before this happens.
            try await deps.remoteConfigManager.refreshIfNeeded()
        } catch {
            logger.warn("Failed to fetch remote config: \(error)")
        }

        // Start syncing system contacts now that we have set up tsAccountManager.
        deps.contactsManager.fetchSystemContactsOnceIfAlreadyAuthorized()

        try? await deps.storageServiceManager.rotateManifest(
            mode: .preservingRecordsIfPossible,
            authedAccount: .implicit,
        )

        await finish()
    }

    private func lastLocalBackupDates(
        bookmarkData: SecurityScopedBookmark,
    ) -> [Date] {
        var isStale = false
        let backupRootURL: URL
        do {
            backupRootURL = try deps.securityScopedBookmarkAccess.urlForBookmarkData(
                bookmarkData,
                isStale: &isStale,
            )
        } catch {
            return []
        }

        if isStale { return [] }

        let hasAccess = deps.securityScopedBookmarkAccess.startAccessToSecurityScopedBookmark(url: backupRootURL)
        guard hasAccess else { return [] }
        defer { deps.securityScopedBookmarkAccess.stopAccessToSecurityScopedBookmark(url: backupRootURL) }

        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: backupRootURL,
                includingPropertiesForKeys: nil,
            )
        } catch {
            return []
        }

        return contents
            .map(\.lastPathComponent)
            .compactMap(LocalFileBackupManager.FileStructure.date(fromBackupDirectoryName:))
            .sorted()
    }

    private typealias AvailableBackup = RegistrationRestoreFromBackupConfirmationState.AvailableBackup
    private func fetchBackupCdnInfo(
        accountEntropyPool: SignalServiceKit.AccountEntropyPool,
        authedAccount: AuthedAccount.Explicit,
    ) async -> RegistrationStep {
        logger.info("")

        do {
            var availableBackups: [AvailableBackup]
            if let bookmarkData = self.persistedState.localFileBackupURLBookmarkData {
                let dates = lastLocalBackupDates(bookmarkData: bookmarkData)
                availableBackups = dates.suffix(2).map { .local($0) }
            } else {
                // For manual restore, fetch the backup info
                let backupServiceAuth = try await self.fetchBackupServiceAuth(
                    accountEntropyPool: accountEntropyPool,
                    authedAccount: authedAccount,
                )
                let cdnInfo = try await self.deps.backupArchiveManager.backupCdnInfo(
                    backupAuth: backupServiceAuth,
                    logger: logger,
                )
                self.inMemoryState.backupMetadataHeader = cdnInfo.metadataHeader
                availableBackups = [.remote(cdnInfo.fileInfo.lastModified, cdnInfo.fileInfo.contentLength, .free)]
            }
            return .confirmRestoreFromBackup(
                RegistrationRestoreFromBackupConfirmationState(
                    mode: .manual,
                    availableBackups: availableBackups,
                ),
            )
        } catch {
            let errorType = self.deps.registrationBackupErrorPresenter.mapToRegistrationError(error: error)
            logger.error("Can't fetch backup info: \(error.localizedDescription)")
            let step = await self.deps.registrationBackupErrorPresenter.presentError(
                error: errorType,
                isQuickRestore: self.persistedState.restoreMode == .quickRestore,
            )

            switch step {
            case .incorrectRecoveryKey, .rateLimited, .fallbackFromRecoveryKey:
                return .enterRecoveryKey(
                    RegistrationEnterAccountEntropyPoolState(
                        canShowBackButton: persistedState.accountIdentity == nil,
                        canShowNoKeyHelpButton: true,
                    ),
                )
            case .skipRestore:
                declineRestore()
                return await nextStep()
            case .tryAgain, .restartQuickRestore, .none:
                return await nextStep()
            }
        }
    }

    /// It is possible that, in the time between the last backup and this restore,
    /// the user has registered without restoring. This can result in the AEP being
    /// rotated and a new ACI+AEP backupId being registered. If this happens,
    /// fetching auth credentials  using the original AEP will fail.
    /// The good news is this may be recoverable by re-registering the passed in ACI+AEP
    /// backupId as the current backupId. Once that is done, silently retry fetching credentials.
    /// If the fetch still fails, throw an error.
    private func fetchBackupServiceAuth(
        accountEntropyPool: SignalServiceKit.AccountEntropyPool,
        authedAccount: AuthedAccount.Explicit,
    ) async throws -> BackupServiceAuth {
        let backupKey = MessageRootBackupKey(accountEntropyPool: accountEntropyPool, aci: authedAccount.aci)
        logger.info("Fetching backup auth [\(accountEntropyPool.getLoggingKey())]")

        func fetchBackupServiceAuth() async throws -> BackupServiceAuth {
            return try await self.deps.backupRequestManager.fetchBackupServiceAuthForRegistration(
                key: backupKey,
                localAci: authedAccount.aci,
                chatServiceAuth: authedAccount.chatServiceAuth,
                logger: logger,
            )
        }

        do {
            return try await fetchBackupServiceAuth()
        } catch SignalError.verificationFailed {
            try await self.deps.backupIdService.updateMessageBackupIdForRegistration(
                key: backupKey,
                auth: authedAccount.chatServiceAuth,
                logger: logger,
            )
            return try await fetchBackupServiceAuth()
        }
    }

    private func finish() async {
        logger.info("")
        // We are done! Wipe everything
        self.inMemoryState = InMemoryState()
        self.db.write { tx in
            self.wipePersistedState(tx)
        }
        // Do any storage service backups we have pending.
        self.deps.storageServiceManager.backupPendingChanges(authedAccount: .implicit)
    }

    private func wipePersistedState(_ tx: DBWriteTransaction) {
        logger.info("")

        self.kvStore.removeValue(forKey: Constants.persistedStateKey, tx: tx)
        self.loader.clearPersistedMode(transaction: tx)
    }

    // MARK: - Pathway

    /// A pathway is a (internal to this class) way of splitting up the distinct sections
    /// of registration to make this class a little more modular. Different pathways
    /// still share state and interact with each other in subtle ways, but for the most
    /// part are independent sequences.
    private enum Pathway: CustomStringConvertible {
        /// The first few screens before we try and register.
        /// (basically, the splash and systems permissions screens)
        case opening
        /// The user has their old device, so display the Quick Restore flow
        /// to allow the user to transfer registration information from the old device
        /// to the new device.
        case quickRestore
        /// The user does not have their old device, but the users intent is to restore
        /// from backup, so move the user into the restore choice/recovery key entry
        /// sooner than would happen in the default registration flow.
        case manualRestore
        /// Attempting to register using the reg recovery password
        /// derived from the SVR master key.
        case registrationRecoveryPassword(phoneNumber: E164, password: RegistrationRecoveryPassword)
        /// Attempting to recover from SVR auth credentials
        /// which let us talk to SVR server, recover the master key,
        /// and swap to the registrationRecoveryPassword path.
        case svrAuthCredential(phoneNumber: E164, authCredential: SVRAuthCredential)
        /// We might have un-verified SVR auth credentials
        /// synced from another device; first we need to check them
        /// with the server and then potentially go to the svrAuthCredential path.
        case svrAuthCredentialCandidates(phoneNumber: E164, authCredentials: [SVR2AuthCredential])
        /// Verifying via SMS code using a `RegistrationSession`.
        /// Used as a fallback if the above paths are unavailable or fail.
        case session(RegistrationSession)
        case signalLogin(InMemorySignalLoginState)
        /// After registration is done, all the steps involving setting up
        /// profile state (which may not be needed). Profile name,
        /// setting up a PIN, etc.
        case profileSetup(AccountIdentity)

        var description: String {
            switch self {
            case .opening: return "opening"
            case .quickRestore: return "quickRestore"
            case .manualRestore: return "manualRestore"
            case .registrationRecoveryPassword: return "registrationRecoveryPassword"
            case .svrAuthCredential: return "svrAuthCredential"
            case .svrAuthCredentialCandidates: return "svrAuthCredentialCandidates"
            case .signalLogin: return "signalLogin"
            case .session: return "session"
            case .profileSetup: return "profileSetup"
            }
        }
    }

    private func getPathway() -> Pathway {
        if
            splashStepToShow() != nil
            || inMemoryState.needsSomePermissions
        {
            return .opening
        }
        if case .registering = mode {
            switch persistedState.restoreMode {
            case .quickRestore:
                let shouldUseQuickRestorePathway: Bool
                switch persistedState.restoreMethod {
                case .none:
                    shouldUseQuickRestorePathway = true
                case .some(.deviceTransfer):
                    shouldUseQuickRestorePathway = true
                case .some(.declined):
                    shouldUseQuickRestorePathway = false
                case .some(.remoteBackup), .some(.localBackup):
                    shouldUseQuickRestorePathway = !inMemoryState.hasConfirmedRestoreFromBackup
                }
                if shouldUseQuickRestorePathway {
                    return .quickRestore
                }
            case .manualRestore:
                let shouldUseManualRestorePathway: Bool
                switch persistedState.restoreMethod {
                case .none:
                    // If the restore method is nil, we need to ask for it, regardless of if
                    // the AEP is present or not.
                    shouldUseManualRestorePathway = true
                case .some(.declined):
                    shouldUseManualRestorePathway = false
                case .some(.deviceTransfer):
                    owsFailDebug("can't device transfer in this flow")
                    fallthrough
                case .some(.remoteBackup), .some(.localBackup):
                    // If the user chooses "Manual Restore" and then "Register Without Number",
                    // that flow ALWAYS requires an AEP, so we don't need to enforce anything
                    // special here. If the user chooses "Manual Restore" and then enters an
                    // E164, and if they want to restore a backup, we must ensure they've
                    // provided an AEP. (Otherwise, if the user has selected the normal
                    // registration path (restoreMethod == .declined), the AEP isn't
                    // necessarily required. If present, the AEP _can_ be used, otherwise PIN
                    // or SMS based registration will happen.)
                    shouldUseManualRestorePathway = persistedState.e164 != nil && inMemoryState.accountEntropyPool == nil
                }
                if shouldUseManualRestorePathway {
                    return .manualRestore
                }
            case .none:
                if case .deviceTransfer = persistedState.restoreMethod {
                    return .quickRestore
                }
            }
        }
        if let session = inMemoryState.session {
            // If we have a session, always use that. We might have obtained SVR
            // credentials midway through a session (if we failed reglock when
            // trying to create the account with the session) so we don't want
            // their presence to override the session path.

            // Conversely, to get off the session path and keep going
            // to e.g. the profile setup, we _must_ clear out the session.
            return .session(session)
        }
        if let signalLoginState = inMemoryState.signalLoginState {
            return .signalLogin(signalLoginState)
        }
        if let accountIdentity = persistedState.accountIdentity {
            // If we have an account identity, that means we already registered
            // or changed number, and we may need to do profile setup.
            // That path may finish right away if we have nothing to set up.
            return .profileSetup(accountIdentity)
        }
        // These paths are only available if the user knows their PIN.
        // If they skipped because they don't know it (or exhausted their guesses),
        // don't bother with them.
        if !persistedState.hasSkippedPinEntry, let phoneNumber = persistedState.e164 {
            if let password = inMemoryState.regRecoveryPw {
                // If we have a reg recover password (but no session), try using that
                // to register.
                // Once again, to get off this path and fall back to session (if it fails)
                // or proceed to profile setup (if it succeeds) we must wipe this state.
                return .registrationRecoveryPassword(phoneNumber: phoneNumber, password: password)
            }
            if let credential = inMemoryState.svrAuthCredential {
                // If we have a validated SVR auth credential, try using that
                // to recover the SVR master key to register.
                // Once again, to get off this path and fall back to session (if it fails)
                // or proceed to reg recovery pw (if it succeeds) we must wipe this state.
                return .svrAuthCredential(phoneNumber: phoneNumber, authCredential: credential)
            }
            if
                let svr2AuthCredentialCandidates = inMemoryState.svr2AuthCredentialCandidates,
                !svr2AuthCredentialCandidates.isEmpty
            {
                // If we have un-vetted candidates, try checking those first
                // and then going to the svrAuthCredential path if one is valid.
                return .svrAuthCredentialCandidates(
                    phoneNumber: phoneNumber,
                    authCredentials: svr2AuthCredentialCandidates,
                )
            }
        }

        // If we have no state to pull from whatsoever, go to the opening.
        return .opening

    }

    private func nextStep(pathway: Pathway) async throws -> RegistrationStep {
        logger.info("Going to next step for \(pathway) pathway")

        switch pathway {
        case .opening:
            return try await nextStepForOpeningPath()
        case .quickRestore:
            return try nextStepForQuickRestore()
        case .manualRestore:
            return nextStepForManualRestore()
        case .registrationRecoveryPassword(let phoneNumber, let password):
            return try await nextStepForRegRecoveryPasswordPath(phoneNumber: phoneNumber, regRecoveryPw: password)
        case .svrAuthCredential(phoneNumber: _, let credential):
            return try await nextStepForSVRAuthCredentialPath(svrAuthCredential: credential)
        case .svrAuthCredentialCandidates(let phoneNumber, let credentials):
            return await nextStepForSVRAuthCredentialCandidatesPath(
                phoneNumber: phoneNumber,
                authCredentials: credentials,
            )
        case .session(let session):
            return try await nextStepForSessionPath(session)
        case .signalLogin(let signalLoginState):
            return try await nextStepForSignalLogin(signalLoginState)
        case .profileSetup(let accountIdentity):
            return try await nextStepForProfileSetup(accountIdentity)
        }
    }

    // MARK: - Opening Pathway

    private func nextStepForOpeningPath() async throws -> RegistrationStep {
        if let splashStep = splashStepToShow() {
            return splashStep
        }
        if inMemoryState.needsSomePermissions {
            // This class is only used for primary device registration
            // which always needs contacts permissions.
            return .permissions
        }
        if inMemoryState.hasEnteredE164, let e164 = persistedState.e164 {
            return try await startSession(e164: e164)
        }
        return .phoneNumberEntry(phoneNumberEntryState())
    }

    private func nextStepForQuickRestore() throws -> RegistrationStep {
        guard let registrationMessage = inMemoryState.registrationMessage else {
            return .scanQuickRegistrationQrCode
        }

        let backupTier: RegistrationStep.RestorePath.BackupTier? = switch registrationMessage.tier {
        case .free: .free
        case .paid: .paid
        case .none: nil
        }

        let platform: RegistrationStep.RestorePath.Platform = switch registrationMessage.platform {
        case .ios: .ios
        case .android: .android
        }

        let useWifiAware = DeviceTransfer.platformSupportsWifiAware() && registrationMessage.capabilites.contains(.wifiaware)

        switch persistedState.restoreMethod {
        case .deviceTransfer:
            if let restoreToken = registrationMessage.restoreMethodToken {
                let deviceTransferCoordinator = try DeviceTransferCoordinator(
                    db: deps.db,
                    deviceSleepManager: deps.deviceSleepManager,
                    deviceTransferRestore: deps.deviceTransferRestore,
                    quickRestoreManager: deps.quickRestoreManager,
                    registrationStateChangeManager: deps.registrationStateChangeManager,
                    restoreMethodToken: restoreToken,
                    restoreMode: .primary,
                    tsAccountManager: deps.tsAccountManager,
                    supportsWifiAware: useWifiAware,
                )
                return .deviceTransfer(deviceTransferCoordinator)
            } else {
                return .scanQuickRegistrationQrCode
            }
        case .remoteBackup, .localBackup:
            // if backup, show the confirmation screen
            var availableBackups: [AvailableBackup]
            if
                persistedState.restoreMethod == .localBackup,
                let bookmarkData = persistedState.localFileBackupURLBookmarkData
            {
                let dates = lastLocalBackupDates(bookmarkData: bookmarkData)
                availableBackups = dates.suffix(2).map { .local($0) }
            } else {
                availableBackups = [.remote(
                    registrationMessage.backupTimestamp.map(Date.init(millisecondsSince1970:)),
                    registrationMessage.backupSizeBytes,
                    registrationMessage.tier ?? .free,
                )]
            }
            return .confirmRestoreFromBackup(
                RegistrationRestoreFromBackupConfirmationState(
                    mode: .quickRestore,
                    availableBackups: availableBackups,
                ),
            )
        case .declined:
            // We shouldn't get back into the QuickRestore pathway after declining, so warn about it
            owsFailDebug("Quick restore declined, but attempting to ask for restore method again.")
            fallthrough
        case .none:
            return .chooseRestoreMethod(RegistrationChooseRestoreMethodState(
                restorePath: .quickRestore(
                    backupTier: backupTier,
                    platform: platform,
                    noBackupOkAction: { [self] in resetRestoreMode() },
                ),
                chooseMethod: { [self] restoreMethod in
                    deps.db.write { tx in
                        switch restoreMethod {
                        case .deviceTransfer:
                            break
                        case .backupRestore:
                            exportStateFromRegistrationMessage(registrationMessage, tx: tx)
                        }
                        _updateRestoreMethod(restoreMethod, tx: tx)
                    }
                },
            ))
        }
    }

    private func nextStepForManualRestore() -> RegistrationStep {
        guard case .manualRestore = persistedState.restoreMode else {
            owsFail("must be manualRestore")
        }
        if persistedState.restoreMethod == nil {
            return .chooseRestoreMethod(chooseRestoreMethodState(restorePath: .manualRestore(
                cancelAction: { [self] in resetRestoreMode() },
            )))
        }

        return .enterRecoveryKey(
            RegistrationEnterAccountEntropyPoolState(
                canShowBackButton: persistedState.accountIdentity == nil,
                canShowNoKeyHelpButton: true,
            ),
        )
    }

    private func splashStepToShow() -> RegistrationStep? {
        if persistedState.hasShownSplash {
            return nil
        }
        switch mode {
        case .registering:
            if persistedState.shouldSkipRegistrationSplash {
                return nil
            }
            return .registrationSplash
        case .changingNumber:
            return .changeNumberSplash
        case .reRegistering:
            return nil
        }
    }

    // MARK: - Registration Recovery Password Pathway

    /// If we have the SVR master key saved locally (e.g. this is re-registration), we can generate the
    /// "Registration Recovery Password" from it, which we can use as an alternative to a verified SMS code session
    /// to register. This path returns the steps to complete that flow.
    private func nextStepForRegRecoveryPasswordPath(phoneNumber e164: E164, regRecoveryPw: RegistrationRecoveryPassword) async throws -> RegistrationStep {
        if let askForPinStep = askForUserPINIfNeeded() {
            return askForPinStep
        }

        if inMemoryState.needsToAskForDeviceTransfer, persistedState.restoreMethod == nil {
            return .chooseRestoreMethod(chooseRestoreMethodState(restorePath: .unspecified))
        } else if
            persistedState.restoreMethod?.isBackup == true,
            inMemoryState.accountEntropyPool == nil
        {
            // If the user chose 'restore from backup', ask them
            // for the AEP before continuing with registration
            return .enterRecoveryKey(
                RegistrationEnterAccountEntropyPoolState(
                    canShowBackButton: persistedState.accountIdentity == nil,
                    canShowNoKeyHelpButton: true,
                ),
            )
        }

        // Attempt to register right away with the password.
        do {
            return try await Retry.performWithMinimumBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                block: {
                    return try await registerForRegRecoveryPwPath(regRecoveryPw: regRecoveryPw, e164: e164)
                },
                onError: {
                    if $0.isNetworkFailureOrTimeout {
                        return .retryAfterBackoff()
                    }
                    if let retryAfter = autoRetryableAfter($0) {
                        return .retryAfterAtLeast(retryAfter)
                    }
                    throw $0
                },
            )
        } catch where error.httpStatusCode == 429 {
            let timeInterval = error.httpResponseHeaders?.retryAfterTimeInterval
            if
                case .manualRestore = persistedState.restoreMode,
                inMemoryState.accountEntropyPool != nil
            {
                inMemoryState.accountEntropyPool = nil
                return .phoneNumberEntry(phoneNumberEntryState(
                    validationError: .rateLimited(.init(
                        expiration: deps.dateProvider().addingTimeInterval(max(timeInterval ?? 15, 15)),
                        e164: e164,
                    )),
                ))
            } else {
                // If we get a long/infinite timeout, just give up and fall back to the
                // session path because reg recovery password-based recovery (for numbered
                // accounts) is best effort.
                logger.error("Rate limited when registering via recovery password; falling back to session.")
                wipeInMemoryStateToPreventSVRPathAttempts()
                return try await startSession(e164: e164)
            }
        }
    }

    private func askForUserPINIfNeeded() -> RegistrationStep? {
        // Don't bother with gathering the PIN if now if we already have an AEP
        // and we're going through a restore path
        guard inMemoryState.askForPinDuringReregistration else { return nil }

        guard let pinFromUser = inMemoryState.pinFromUser else {
            // We need the user to confirm their pin.
            return .pinEntry(RegistrationPinState(
                // We can skip which will stop trying to use reg recovery.
                operation: .enteringExistingPin(skippability: .canSkip, remainingAttempts: nil),
                error: nil,
                contactSupportMode: self.contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        }

        if
            let pinFromDisk = inMemoryState.pinFromDisk,
            pinFromDisk != pinFromUser
        {
            logger.warn("PIN mismatch; should be prevented at submission time.")
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(skippability: .canSkip, remainingAttempts: nil),
                error: .wrongPin(wrongPin: pinFromUser),
                contactSupportMode: self.contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        }
        return nil
    }

    private func registerForRegRecoveryPwPath(
        regRecoveryPw: RegistrationRecoveryPassword,
        e164: E164,
    ) async throws -> RegistrationStep {
        let reglockToken = shouldUseReglock(forPhoneNumber: e164) ? inMemoryState.reglockToken : nil
        // NOTE: it is not possible for our e164 to be rejected here; the entire request
        // may be rejected for being malformed, but if the e164 is invalidly formatted
        // that will just look to the server like our reg recovery password is incorrect.
        // This shouldn't be possible in practice; we get here either by having had an
        // e164 from a previously registered account on this device, or by getting
        // confirmation from the auth credential check endpoint that the e164 was good.
        do {
            let accountIdentity: AccountIdentity
            let accountState: AccountState?
            switch mode {
            case .registering, .reRegistering:
                (accountIdentity, accountState) = try await makeRegisterRequest(.recoveryPassword(
                    phoneNumber: e164,
                    recoveryPassword: regRecoveryPw,
                    reglockToken: reglockToken,
                ))
            case .changingNumber(let changeNumberState):
                if let pniState = changeNumberState.pniState {
                    // We had an in flight change number that was interrupted, recover.
                    try await recoverPendingPniChangeNumberState(
                        changeNumberState: changeNumberState,
                        pniState: pniState,
                    )
                    return await nextStep()
                }
                accountIdentity = try await makeChangeNumberRequest(
                    newPhoneNumber: e164,
                    requestContext: .recoveryPassword(regRecoveryPw),
                    reglockToken: reglockToken,
                    changeNumberState: changeNumberState,
                )
                accountState = nil
            }
            // We have succeeded! Set the account identity response
            // so nextStep() will take us to the profile setup path.
            db.write { tx in
                updatePersistedState(tx) {
                    $0.accountIdentity = accountIdentity
                    $0.accountState = accountState
                }
            }
            return await nextStep()
        } catch is Registration.ReglockError {
            if reglockToken == nil {
                // We failed reglock because we didn't even try it!
                // Try again with reglock included this time.
                db.write { tx in
                    self.updatePersistedState(tx) {
                        $0.e164WithKnownReglockEnabled = e164
                    }
                }
                return await nextStep()
            } else {
                // We tried our reglock token and it failed.
                switch mode {
                case .registering, .reRegistering:
                    // Both the reglock and the reg recovery password are derived from the SVR master key.
                    // Its weird that we'd get this response implying the recovery password is right
                    // but the reglock token is wrong, but lets assume our SVR master secret is just
                    // wrong entirely and reset _all_ SVR state so we go through sms verification.
                    db.write { tx in
                        // We want to wipe credentials on disk too; we don't want to retry it on next app launch.
                        // Its possible we tried svr2 and kbs has the right info, or vice versa, but this is all
                        // best effort anyway; just fall back to session-based registration.
                        deps.svrAuthCredentialManager.removeSVR2CredentialsForCurrentUser(tx)
                        deps.ows2FAManager.clearLocalPinCode(tx)
                        self.updatePersistedState(tx) {
                            $0.e164WithKnownReglockEnabled = e164
                        }
                    }
                case .changingNumber:
                    db.write { tx in
                        // If changing number we don't wanna wipe our SVR data;
                        // its still good for the previous number. just note the reglock
                        // and keep going.
                        self.updatePersistedState(tx) {
                            $0.e164WithKnownReglockEnabled = e164
                        }
                    }
                }
                // If changing number, we never want to wipe local our SVR secret.
                // Just pretend we don't have it by wiping

                wipeInMemoryStateToPreventSVRPathAttempts()

                // Start a session so we go down that path to recovery, challenging
                // the reglock we just failed so we can eventually get in.
                return try await startSession(e164: e164)
            }
        } catch is Registration.RecoveryPasswordRejectedError {
            // If the user attempted to register the account using an incorrect AEP (sourced either
            // from a QuickRestore registration message or manual entry), present an error, reset some
            // state, and route the user back to the key entry method used to get here.
            if
                let restoreMode = persistedState.restoreMode,
                inMemoryState.accountEntropyPool != nil
            {
                let result = await self.deps.registrationBackupErrorPresenter.presentError(
                    error: .recoveryKeyRegistrationFailed(attempts: inMemoryState.numberOfRecoveryKeyTries),
                    isQuickRestore: restoreMode == .quickRestore,
                )
                switch result {
                case .skipRestore, .none:
                    owsFailDebug("Encountered unexpected recovery path for incorrect recovery key.")
                    fallthrough
                case .fallbackFromRecoveryKey:
                    switchFromRecoveryKeyPathToSvrPath()
                    return await nextStep()
                case .incorrectRecoveryKey, .tryAgain:
                    inMemoryState.numberOfRecoveryKeyTries += 1
                    return .enterRecoveryKey(.init(canShowBackButton: true, canShowNoKeyHelpButton: true))
                case .restartQuickRestore, .rateLimited:
                    // If restarting the QuickRestore flow, allow the user a chance to
                    // to choose the restore method again.
                    db.write { tx in
                        updatePersistedState(tx) {
                            $0.restoreMethod = nil
                        }
                    }
                    return .scanQuickRegistrationQrCode
                }
            }

            // The reg recovery password was wrong. This can happen for two reasons:
            // 1) We have the wrong SVR master key locally
            // 2) We have been reglock challenged, forcing us to re-register via session
            // If it were just the former case, we'd wipe our known-wrong SVR master key.
            // But the latter case means we want to go through session path registration,
            // and re-upload our local SVR master secret, so we don't want to wipe it.
            // (If we wiped it and our SVR server guesses were consumed by the reglock-challenger,
            // we'd be outta luck and have no way to recover).
            //
            // Because the master key can be much more fluid in an AEP world, there is a
            // much more common case that the SVR master key is wrong, but we can still fetch a
            // valid master key from SVR. To that point, don't clear out the SVR auth credentials here.
            // Instead, clear out just the piece of information we now know to be invalid to inform
            // the state machine to bypass any RRP attempts and fall back to fetching from SVR (or
            // restoring to starting a session from scratch)
            //
            // However, we should only attempt to restore from SVR once. If we successfully restore
            // from SVR, and still encounter this error, we
            // (a) have already restored so don't need the svrCredentials any longer, and
            // (b) should revert back to session based registration.
            if persistedState.hasRestoredFromSVR {
                db.write { tx in
                    // We do want to clear out any credentials permanently; we know we
                    // have to use the session path so credentials aren't helpful.
                    if let svr2Credential = inMemoryState.svrAuthCredential {
                        deps.svrAuthCredentialManager.deleteInvalidCredentials([svr2Credential], tx)
                    }
                }
                wipeInMemoryStateToPreventSVRPathAttempts()
            } else {
                inMemoryState.regRecoveryPw = nil
            }

            // Instead of moving directly to starting a session, like we do in the .reglockFailed case above,
            // let the state machine determine next steps.  It may be the user had a bad
            // local key, and can still fetch from SVR.  If we attempt to refetch SVR credentials and fail,
            // we'll implicitly end up in the startSession() state anyway.
            return await nextStep()
        } catch is Registration.DeviceTransferPossibleError {
            // Device transfer can happen, let the user pick.
            inMemoryState.needsToAskForDeviceTransfer = true
            return await nextStep()
        }
    }

    private func loadSVRAuthCredentialCandidates(_ tx: DBReadTransaction) {
        let svr2AuthCredentialCandidates: [SVR2AuthCredential] = deps.svrAuthCredentialManager.getAuthCredentials(tx)
        if !svr2AuthCredentialCandidates.isEmpty {
            inMemoryState.svr2AuthCredentialCandidates = svr2AuthCredentialCandidates
        }
    }

    private func wipeInMemoryStateToPreventSVRPathAttempts() {
        inMemoryState.regRecoveryPw = nil
        inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = true
        // Wiping auth credential state too. It's possible that the remote master key is current
        // even if our local one is outdated, so we'll make a note to restore the remote one after
        // registration. For the time being, we can move forward without the master key.
        inMemoryState.svrAuthCredential = nil
        inMemoryState.svr2AuthCredentialCandidates = nil
    }

    // MARK: - SVR Auth Credential Pathway

    /// If we don't have the SVR master key saved locally but we do have a SVR auth credential,
    /// we can use it to talk to the SVR server and, together with the user-entered PIN, recover the
    /// full SVR master key. Then we use the Registration Recovery Password registration flow.
    /// (If we had the SVR master key saved locally to begin with, we would have just used it right away.)
    private func nextStepForSVRAuthCredentialPath(
        svrAuthCredential: SVRAuthCredential,
    ) async throws -> RegistrationStep {
        guard let pin = inMemoryState.pinFromUser else {
            // We don't have a pin at all, ask the user for it.
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(skippability: .canSkip, remainingAttempts: nil),
                error: nil,
                contactSupportMode: contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        }

        return try await restoreSVRMasterSecretForAuthCredentialPath(
            pin: pin,
            credential: svrAuthCredential,
        )
    }

    private func restoreSVRMasterSecretForAuthCredentialPath(
        pin: String,
        credential: SVRAuthCredential,
    ) async throws -> RegistrationStep {
        do {
            let masterKey = try await Retry.performWithBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                isRetryable: { !($0 is SVR.RestoreMasterKeyError) },
                block: {
                    return try await deps.svr.restoreMasterKey(
                        pin: pin,
                        authMethod: .svrAuth(credential, backup: nil),
                    )
                },
            )
            db.write {
                updatePersistedState($0) { state in
                    state.recoveredSVRMasterKey = masterKey
                    state.hasRestoredFromSVR = true
                }
                updateMasterKeyAndLocalState(masterKey: masterKey, tx: $0)
            }
            return await nextStep()
        } catch SVR.RestoreMasterKeyError.wrongPin(let remainingAttempts) {
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(
                    skippability: .canSkip,
                    remainingAttempts: UInt(remainingAttempts),
                ),
                error: .wrongPin(wrongPin: pin),
                contactSupportMode: contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        } catch SVR.RestoreMasterKeyError.notFound {
            // If we are unable to talk to SVR, it got wiped and we can't
            // recover. Give it all up and wipe our SVR info.
            wipeInMemoryStateToPreventSVRPathAttempts()
            inMemoryState.pinFromUser = nil
            db.write { tx in
                self.updatePersistedState(tx) {
                    $0.hasGivenUpTryingToRestoreWithSVR = true
                }
            }
            return .pinAttemptsExhaustedWithoutReglock(
                .init(mode: .restoringRegistrationRecoveryPassword),
            )
        } catch where !error.isNetworkFailureOrTimeout {
            inMemoryState.pinFromUser = nil
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(skippability: .canSkip, remainingAttempts: nil),
                error: .serverError,
                contactSupportMode: contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        }
    }

    private func updateLogger(masterKey: MasterKey?) {
        let logSuffix: String
        if let masterKey {
            logSuffix = "[\(String(masterKey.deriveLoggingKey().rawData.hexadecimalString.suffix(4)))]"
        } else {
            logSuffix = "[NoKey]"
        }
        self.logger = baseLogger.suffixed(with: logSuffix)
    }

    private func updateMasterKeyAndLocalState(masterKey: MasterKey?, tx: DBWriteTransaction) {
        let localMasterKey = masterKey
        updateLogger(masterKey: masterKey)
        let regRecoveryPw = localMasterKey?.deriveRegistrationRecoveryPassword()
        inMemoryState.regRecoveryPw = regRecoveryPw
        if regRecoveryPw != nil {
            updatePersistedState(tx) { $0.shouldSkipRegistrationSplash = true }
        }
        inMemoryState.reglockToken = localMasterKey?.deriveRegistrationLock()
        // If we have a local master key, there's no need to restore after
        // registration. If we're going through the Signal Login pathway, we
        // already have the "right" (aka "live") AEP for the account, so we don't
        // need to pull anything from SVR.
        inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = localMasterKey == nil && persistedState.liveAccountEntropyPool == nil
        inMemoryState.didHaveSVRBackupsPriorToReg = deps.ows2FAManager.shouldMasterKeyBeBackedUp(tx: tx)
    }

    // MARK: - SVR Auth Credential Candidates Pathway

    private func nextStepForSVRAuthCredentialCandidatesPath(
        phoneNumber e164: E164,
        authCredentials: [SVR2AuthCredential],
    ) async -> RegistrationStep {
        // Regardless of whether this succeeds or fails, we want to move on to the
        // next step, so wipe the candidates so we don't re-check them.
        self.inMemoryState.svr2AuthCredentialCandidates = nil
        self.inMemoryState.svrAuthCredential = try? await Retry.performWithBackoff(
            maxAttempts: Constants.networkErrorRetries + 1,
            isRetryable: { $0.isNetworkFailureOrTimeout },
            block: {
                return try await makeSVR2AuthCredentialCheckRequest(
                    svr2AuthCredentialCandidates: authCredentials,
                    e164: e164,
                )
            },
        )
        return await nextStep()
    }

    private func makeSVR2AuthCredentialCheckRequest(
        svr2AuthCredentialCandidates: [SVR2AuthCredential],
        e164: E164,
    ) async throws -> SVR2AuthCredential? {
        let response = try await Service.makeSVR2AuthCheckRequest(
            e164: e164,
            candidateCredentials: svr2AuthCredentialCandidates,
            networkManager: deps.networkManager,
            logger: logger,
        )
        var matchedCredential: SVR2AuthCredential?
        var invalidCredentials = [SVR2AuthCredential]()
        for candidate in svr2AuthCredentialCandidates {
            let result = response.result(for: candidate)
            switch result {
            case .match:
                matchedCredential = candidate
            case .notMatch:
                // Still valid, keep it around but don't use it.
                continue
            case .invalid, .none:
                invalidCredentials.append(candidate)
            }
        }
        if !invalidCredentials.isEmpty {
            self.db.write { tx in
                self.deps.svrAuthCredentialManager.deleteInvalidCredentials(invalidCredentials, tx)
            }
        }
        return matchedCredential
    }

    // MARK: - RegistrationSession Pathway

    private func nextStepForSessionPath(_ session: RegistrationSession) async throws -> RegistrationStep {
        switch persistedState.sessionState?.reglockState ?? .none {
        case .none:
            break
        case let .reglocked(svrAuthCredential, reglockExpirationDate):
            guard let svrAuthCredential = svrAuthCredential.svr2 else {
                // If we don't have a useable credential, we are stuck.
                logger.warn(
                    "Reglocked with no usable SVR2 credential; waiting out the lock."
                        + " expiresIn: \(Int(reglockExpirationDate.timeIntervalSince(deps.dateProvider())))s",
                )
                db.write { tx in
                    self.updatePersistedSessionState(session: session, tx) {
                        $0.reglockState = .waitingTimeout(expirationDate: reglockExpirationDate)
                    }
                }
                return await nextStep()
            }

            // If the user has already supplied an AEP, this should be possible to use
            if let aep = inMemoryState.accountEntropyPool {
                logger.info("Reglocked; deriving the reglock token from the recovery key the user gave us")
                self.db.write { tx in
                    let masterKey = aep.getMasterKey()
                    self.updatePersistedState(tx) {
                        $0.recoveredSVRMasterKey = masterKey
                        $0.hasGivenUpTryingToRestoreWithSVR = true
                    }
                    self.updatePersistedSessionState(session: session, tx) {
                        // Now we have the state we need to get past reglock.
                        $0.reglockState = .none
                    }
                }
                return await nextStep()
            } else if let pinFromUser = inMemoryState.pinFromUser {
                // Otherwise, if the user has a PIN, restore the master key from SVR
                logger.info("Reglocked; restoring the master key from SVR with the user's PIN")
                return try await restoreSVRMasterSecretForSessionPathReglock(
                    session: session,
                    pin: pinFromUser,
                    svrAuthCredential: svrAuthCredential,
                    reglockExpirationDate: reglockExpirationDate,
                    failureCount: 0,
                )
            } else {
                // And, if none of the above is true, go ahead and prompt for the users PIN
                logger.info("Reglocked with neither a recovery key nor a PIN; asking for the PIN")
                return .pinEntry(RegistrationPinState(
                    operation: .enteringExistingPin(
                        skippability: .unskippable,
                        remainingAttempts: nil,
                    ),
                    error: .none,
                    contactSupportMode: contactSupportRegistrationPINMode(),
                    exitConfiguration: pinCodeEntryExitConfiguration(),
                ))
            }
        case .waitingTimeout(let reglockExpirationDate):
            if deps.dateProvider() >= reglockExpirationDate {
                // We've passed the time needed and reglock should be expired.
                // Wipe our state and proceed.
                logger.info("Reglock has expired; clearing it and continuing")
                db.write { tx in
                    self.updatePersistedSessionState(session: session, tx) {
                        $0.reglockState = .none
                    }
                }
                return await nextStep()
            }
            return .reglockTimeout(RegistrationReglockTimeoutState(
                reglockExpirationDate: reglockExpirationDate,
                acknowledgeAction: reglockTimeoutAcknowledgeAction,
            ))
        }

        if inMemoryState.needsToAskForDeviceTransfer, !persistedState.hasDeclinedTransfer {
            return .chooseRestoreMethod(chooseRestoreMethodState(restorePath: .unspecified))
        }

        if session.verified {
            // We have to complete registration.
            let sessionFromBeforeRequest = session
            do {
                return try await Retry.performWithMinimumBackoff(
                    maxAttempts: Constants.networkErrorRetries + 1,
                    block: {
                        return try await makeRegisterOrChangeNumberRequestFromSession(session)
                    },
                    onError: {
                        if $0.isNetworkFailureOrTimeout {
                            return .retryAfterBackoff()
                        }
                        if let retryAfter = autoRetryableAfter($0) {
                            return .retryAfterAtLeast(retryAfter)
                        }
                        throw $0
                    },
                )
            } catch where error.httpStatusCode == 429 {
                let timeInterval = error.httpResponseHeaders?.retryAfterTimeInterval
                if let timeInterval {
                    let timeoutDate = self.deps.dateProvider().addingTimeInterval(max(timeInterval, 15))
                    self.db.write { tx in
                        self.updatePersistedSessionState(session: sessionFromBeforeRequest, tx) {
                            $0.createAccountTimeout = timeoutDate
                        }
                    }
                } else {
                    db.write { self.resetSession($0) }
                }
                return await nextStep()
            }
        }

        // We show the code entry screen if we've ever tried sending
        // a verification code, even if that send failed.
        // Note we will re-emit validation errors on every `nextStep()` call,
        // and it is up to the view controller to ignore duplicates.
        let shouldShowCodeEntryStep: Bool
        let codeEntryValidationError: RegistrationVerificationValidationError?
        var pendingCodeTransport = inMemoryState.pendingCodeTransport

        switch persistedState.sessionState?.initialCodeRequestState {
        case .none:
            shouldShowCodeEntryStep = false
            codeEntryValidationError = nil
        case .neverRequested:
            shouldShowCodeEntryStep = false
            codeEntryValidationError = nil
            if pendingCodeTransport == nil {
                // If we've never requested a code before, and aren't about to,
                // we should automatically request an sms code.
                pendingCodeTransport = .sms
            }
        case .requested:
            shouldShowCodeEntryStep = true
            codeEntryValidationError = nil
        case .smsTransportFailed:
            shouldShowCodeEntryStep = true
            codeEntryValidationError = .failedInitialTransport(failedTransport: .sms)
        case .transientProviderFailure:
            shouldShowCodeEntryStep = true
            codeEntryValidationError = .providerFailure(isPermanent: false)
        case .permanentProviderFailure:
            shouldShowCodeEntryStep = true
            codeEntryValidationError = .providerFailure(isPermanent: true)
        case .exhaustedCodeAttempts:
            shouldShowCodeEntryStep = true
            codeEntryValidationError = .submitCodeTimeout
        case .failedToRequest:
            shouldShowCodeEntryStep = true
            codeEntryValidationError = .genericCodeRequestError(isNetworkError: false)
        }

        // If we have a pending transport to which we want to send a code,
        // try and do that, regardless of other state.
        if let pendingCodeTransport {
            guard session.allowedToRequestCode else {
                return try await attemptToFulfillAvailableChallengesWaitingIfNeeded(for: session)
            }

            // If we have pending transport and can send, send.
            switch pendingCodeTransport {
            case .sms:
                if let nextSMSDate = session.nextSMSDate, nextSMSDate <= deps.dateProvider() {
                    return try await requestSessionCode(session: session, transport: pendingCodeTransport)
                } else {
                    // Inability to send puts on the verification entry screen, so the
                    // user can try the alternate transport manually.
                    return .verificationCodeEntry(verificationCodeEntryState(
                        session: session,
                        validationError: .smsResendTimeout,
                    ))
                }
            case .voice:
                if let nextCallDate = session.nextCallDate, nextCallDate <= deps.dateProvider() {
                    return try await requestSessionCode(session: session, transport: pendingCodeTransport)
                } else {
                    // Inability to send puts on the verification entry screen, so the
                    // user can try the alternate transport manually.
                    return .verificationCodeEntry(verificationCodeEntryState(
                        session: session,
                        validationError: .voiceResendTimeout,
                    ))
                }
            }
        }

        if shouldShowCodeEntryStep {
            return .verificationCodeEntry(verificationCodeEntryState(
                session: session,
                validationError: codeEntryValidationError,
            ))
        }

        // Otherwise we have no code awaiting submission and aren't
        // trying to send one yet, so just go to phone number entry.
        return .phoneNumberEntry(phoneNumberEntryState())
    }

    private func processSession(
        _ session: RegistrationSession?,
        initialCodeRequestState: PersistedState.SessionState.InitialCodeRequestState? = nil,
        _ transaction: DBWriteTransaction,
    ) {
        if
            let session,
            !session.verified,
            sessionCanNeverRequestVerificationCode(session)
        {
            // If our session is unverified and will never be able to request a
            // verification code, wipe it.
            resetSession(transaction)
            return
        }

        if session == nil || persistedState.sessionState?.sessionId != session?.id {
            self.updatePersistedState(transaction) {
                $0.sessionState = session.map { .init(sessionId: $0.id) }
            }
        }

        var newInitialCodeRequestState = initialCodeRequestState
        if session?.nextVerificationAttempt != nil {
            // If we can submit a code, we must have requested
            // at least once.
            newInitialCodeRequestState = .requested
        }
        let oldInitialCodeRequestState = persistedState.sessionState?.initialCodeRequestState
        switch (oldInitialCodeRequestState, newInitialCodeRequestState) {
        case
            (.none, _),
            (.smsTransportFailed, _),
            (.transientProviderFailure, _),
            (.permanentProviderFailure, _),
            (.failedToRequest, _),
            (.neverRequested, _),
            (.exhaustedCodeAttempts, _),
            (.requested, .exhaustedCodeAttempts):
            if let newInitialCodeRequestState, newInitialCodeRequestState != persistedState.sessionState?.initialCodeRequestState {
                self.updatePersistedState(transaction) {
                    var sessionState = $0.sessionState
                    sessionState?.initialCodeRequestState = newInitialCodeRequestState
                    $0.sessionState = sessionState
                }
            }
        case (.requested, _):
            // Don't overwrite already requested state under any circumstances.
            break
        }

        inMemoryState.session = session
    }

    /// Returns whether the given session will never be able to request a
    /// verification code. If given `!session.verified`, then this represents a
    /// dead-ended session.
    private func sessionCanNeverRequestVerificationCode(_ session: RegistrationSession) -> Bool {
        if
            !session.allowedToRequestCode,
            session.requestedInformation.isEmpty,
            !session.hasUnknownChallengeRequiringAppUpdate
        {
            // We aren't allowed to request a code, and there's no challenges we
            // could complete to be able to do so.
            return true
        } else if
            session.allowedToRequestCode,
            session.nextSMS == nil,
            session.nextCall == nil,
            session.nextVerificationAttempt == nil
        {
            // We're "allowed" to request a code, but in practice we're out of
            // attempts.
            return true
        }

        return false
    }

    private func resetSession(_ transaction: DBWriteTransaction) {
        inMemoryState.session = nil
        inMemoryState.pendingCodeTransport = nil
        // Force the user to enter an e164 again
        // when making a new session.
        inMemoryState.hasEnteredE164 = false
        self.updatePersistedState(transaction) {
            $0.sessionState = nil
        }
        self.deps.sessionManager.clearPersistedSession(transaction)
    }

    private func makeRegisterOrChangeNumberRequestFromSession(_ session: RegistrationSession) async throws -> RegistrationStep {
        if
            let timeoutDate = persistedState.sessionState?.createAccountTimeout,
            deps.dateProvider() < timeoutDate
        {
            return .phoneNumberEntry(phoneNumberEntryState(
                validationError: .rateLimited(.init(
                    expiration: timeoutDate,
                    e164: session.e164,
                )),
            ))
        }
        let reglockToken = shouldUseReglock(forPhoneNumber: session.e164) ? inMemoryState.reglockToken : nil
        do {
            let accountIdentity: AccountIdentity
            let accountState: AccountState?
            switch mode {
            case .registering, .reRegistering:
                (accountIdentity, accountState) = try await makeRegisterRequest(.sessionId(
                    phoneNumber: session.e164,
                    sessionId: session.id,
                    reglockToken: reglockToken,
                ))
            case .changingNumber(let changeNumberState):
                if let pniState = changeNumberState.pniState {
                    // We had an in flight change number that was interrupted, recover.
                    try await recoverPendingPniChangeNumberState(
                        changeNumberState: changeNumberState,
                        pniState: pniState,
                    )
                    return await nextStep()
                }
                accountIdentity = try await makeChangeNumberRequest(
                    newPhoneNumber: session.e164,
                    requestContext: .sessionId(session.id),
                    reglockToken: reglockToken,
                    changeNumberState: changeNumberState,
                )
                accountState = nil
            }
            inMemoryState.session = nil
            db.write { tx in
                // We can clear the session now!
                deps.sessionManager.clearPersistedSession(tx)
                updatePersistedState(tx) {
                    $0.accountIdentity = accountIdentity
                    $0.accountState = accountState
                    $0.sessionState = nil
                    // If PIN entry was skipped before registering,
                    // reset this to false so the user is asked to create a
                    // PIN, or disable PINs entirely
                    $0.hasSkippedPinEntry = false
                }
            }
            // Should take us to the profile setup flow since
            // the identity response is set.
            return await nextStep()
        } catch let error as Registration.ReglockError {
            let reglockFailure = error.failureResponse
            let reglockExpirationDate = self.deps.dateProvider().addingTimeInterval(TimeInterval(reglockFailure.timeRemainingMs / 1000))
            logger.warn(
                "Registration rejected by reglock."
                    + " expiresIn: \(reglockFailure.timeRemainingMs / 1000)s,"
                    + " sentReglockToken: \(reglockToken != nil),"
                    + " haveRecoveryKey: \(inMemoryState.accountEntropyPool != nil),"
                    + " hasGivenUpTryingToRestoreWithSVR: \(persistedState.hasGivenUpTryingToRestoreWithSVR)",
            )

            guard
                (
                    inMemoryState.accountEntropyPool != nil ||
                        !persistedState.hasGivenUpTryingToRestoreWithSVR
                )
            else {
                // If we haven't set an AEP, and have already exhausted our SVR backup attempts, we are stuck.
                logger.warn("No recovery key left to try and SVR restore already given up on; waiting out the lock")
                db.write { tx in
                    self.updatePersistedSessionState(session: session, tx) {
                        $0.reglockState = .waitingTimeout(expirationDate: reglockExpirationDate)
                    }
                    self.updatePersistedState(tx) {
                        $0.e164WithKnownReglockEnabled = session.e164
                    }
                }
                return await nextStep()
            }
            // We need the user to enter their PIN so we can get through reglock.
            // So we set up the state we need (the SVR credential)
            // and go to the next step which should look at the state and take us to the right place.
            if let reglockToken {
                // if we have a an AEP, and it matches we sent previously, we need to ask
                // the user to re-enter the AEP.
                if
                    let masterKey = inMemoryState.accountEntropyPool?.getMasterKey(),
                    reglockToken == masterKey.deriveRegistrationLock()
                {
                    logger.info("The recovery key we have is the one reglock rejected; asking for a different one")
                    return .enterRecoveryKey(RegistrationEnterAccountEntropyPoolState(
                        canShowBackButton: false,
                        canShowNoKeyHelpButton: false,
                    ))
                }

                // We were already trying reglock, and the token was wrong.
                // that means the whole thing is stuck. wait out the reglock.
                logger.warn("The reglock token we sent was wrong and we have no better one; waiting out the lock")
                db.write { tx in
                    self.updatePersistedSessionState(session: session, tx) {
                        $0.reglockState = .waitingTimeout(expirationDate: reglockExpirationDate)
                    }
                    self.updatePersistedState(tx) {
                        $0.e164WithKnownReglockEnabled = session.e164
                    }
                }
                return await nextStep()
            } else {
                logger.info("First reglock challenge; storing the SVR2 credential so we can try to get past it")
                let persistedCredential = PersistedState.SessionState.ReglockState.SVRAuthCredential(
                    svr2: reglockFailure.svr2AuthCredential,
                )
                db.write { tx in
                    self.updatePersistedSessionState(session: session, tx) {
                        $0.reglockState = .reglocked(
                            credential: persistedCredential,
                            expirationDate: reglockExpirationDate,
                        )
                    }
                    self.updatePersistedState(tx) {
                        $0.e164WithKnownReglockEnabled = session.e164
                        // If we skipped for reg recovery, unskip now.
                        $0.hasSkippedPinEntry = false
                    }
                }
                return await nextStep()
            }
        } catch is Registration.SessionRejectedError {
            // The session is invalid; we have to wipe it and potentially start again.
            db.write { self.resetSession($0) }
            return await nextStep()
        } catch is Registration.DeviceTransferPossibleError {
            inMemoryState.needsToAskForDeviceTransfer = true
            return await nextStep()
        }
    }

    private func startSession(
        e164: E164,
    ) async throws -> RegistrationStep {
        do {
            try await Retry.performWithMinimumBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                block: {
                    return try await _startSession(e164: e164)
                },
                onError: {
                    if $0.isNetworkFailureOrTimeout {
                        return .retryAfterBackoff()
                    }
                    if let retryAfter = autoRetryableAfter($0) {
                        return .retryAfterAtLeast(retryAfter)
                    }
                    throw $0
                },
            )
            return await nextStep()
        } catch where error.httpStatusCode == 400 || error.httpStatusCode == 422 {
            return .phoneNumberEntry(phoneNumberEntryState(
                validationError: .invalidE164(.init(invalidE164: e164)),
            ))
        } catch where error.httpStatusCode == 429 {
            let timeInterval = error.httpResponseHeaders?.retryAfterTimeInterval
            return .phoneNumberEntry(phoneNumberEntryState(
                validationError: .rateLimited(.init(
                    expiration: deps.dateProvider().addingTimeInterval(max(timeInterval ?? 15, 15)),
                    e164: e164,
                )),
            ))
        }
    }

    private func _startSession(e164: E164) async throws {
        let tokenResult = try? await deps.pushRegistrationManager.requestPushToken()

        let session = try await deps.sessionManager.beginOrRestoreSession(
            e164: e164,
            apnsToken: tokenResult?.apnsToken,
            logger: logger,
        )

        if sessionCanNeverRequestVerificationCode(session) {
            db.write { resetSession($0) }
            throw Registration.VerificationCodeError.providerFailure
        }

        db.write { tx in
            self.processSession(session, tx)

            if tokenResult == nil {
                self.noPreAuthChallengeTokenWillArrive(session: session, transaction: tx)
            } else {
                self.prepareToReceivePreAuthChallengeToken(session: session, transaction: tx)
            }
        }
    }

    private func requestSessionCode(
        session: RegistrationSession,
        transport: Registration.CodeTransport,
    ) async throws -> RegistrationStep {
        var session = session
        do {
            try await Retry.performWithMinimumBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                block: {
                    try await self.deps.sessionManager.requestVerificationCode(
                        for: &session,
                        transport: transport,
                        logger: logger,
                    )
                },
                onError: {
                    if $0.isNetworkFailureOrTimeout {
                        return .retryAfterBackoff()
                    }
                    if $0.httpStatusCode == Registration.RequestVerificationCodeErrorCode.rateLimited.rawValue {
                        let timeInterval: TimeInterval?
                        switch transport {
                        case .sms:
                            timeInterval = session.nextSMS
                        case .voice:
                            timeInterval = session.nextCall
                        }
                        if
                            session.allowedToRequestCode,
                            let timeInterval,
                            timeInterval < Constants.autoRetryInterval,
                            let retryAfterHeader = $0.httpResponseHeaders?.retryAfterTimeInterval,
                            retryAfterHeader < Constants.autoRetryInterval
                        {
                            self.db.write { self.processSession(session, $0) }
                            return .retryAfterAtLeast(max(timeInterval, retryAfterHeader))
                        }
                    }
                    throw $0
                },
            )
            inMemoryState.pendingCodeTransport = nil
            db.write {
                self.processSession(session, initialCodeRequestState: .requested, $0)
            }
            return await nextStep()
        } catch where error.httpStatusCode == Registration.RequestVerificationCodeErrorCode.notYetAllowed.rawValue {
            // Whatever caused this should be represented on the session itself,
            // and once we unblock we should retry sending so don't clear the pending
            // code transport.
            db.write { self.processSession(session, $0) }
            return await nextStep()
        } catch where error.httpStatusCode == Registration.RequestVerificationCodeErrorCode.notEverSupported.rawValue {
            // We failed with the current transport, but another transport
            // might work.
            db.write { self.processSession(session, initialCodeRequestState: .smsTransportFailed, $0) }
            // Wipe the pending code request, so we don't auto-retry.
            inMemoryState.pendingCodeTransport = nil
            return await nextStep()
        } catch let error as Registration.MissingSessionError {
            self.inMemoryState.pendingCodeTransport = nil
            self.db.write { self.resetSession($0) }
            throw error
        } catch let error as Registration.RequestRejectedByProviderError {
            let failureResponse = error.failureResponse
            db.write { tx in
                self.processSession(
                    session,
                    initialCodeRequestState: failureResponse.isPermanent
                        ? .permanentProviderFailure
                        : .transientProviderFailure,
                    tx,
                )
            }
            // Wipe the pending code request, so we don't auto-retry.
            inMemoryState.pendingCodeTransport = nil
            return await nextStep()
        } catch where error.httpStatusCode == Registration.RequestVerificationCodeErrorCode.rateLimited.rawValue {
            let timeInterval: TimeInterval?
            switch transport {
            case .sms:
                timeInterval = session.nextSMS
            case .voice:
                timeInterval = session.nextCall
            }
            do {
                inMemoryState.pendingCodeTransport = nil
                if session.nextVerificationAttemptDate != nil {
                    db.write {
                        self.processSession(session, initialCodeRequestState: .requested, $0)
                    }
                    // Show an error on the verification code entry screen.
                    return .verificationCodeEntry(verificationCodeEntryState(
                        session: session,
                        validationError: {
                            switch transport {
                            case .sms: return .smsResendTimeout
                            case .voice: return .voiceResendTimeout
                            }
                        }(),
                    ))
                } else if session.allowedToRequestCode, let timeInterval {
                    db.write {
                        self.processSession(session, initialCodeRequestState: .failedToRequest, $0)
                    }
                    // We were trying to resend from the phone number screen.
                    return .phoneNumberEntry(self.phoneNumberEntryState(
                        validationError: .rateLimited(.init(
                            expiration: self.deps.dateProvider().addingTimeInterval(max(timeInterval, 15)),
                            e164: session.e164,
                        )),
                    ))
                } else {
                    // Can't send a code, session is useless.
                    db.write { self.resetSession($0) }
                    throw error
                }
            }
        } catch {
            inMemoryState.pendingCodeTransport = nil
            db.write {
                self.processSession(session, initialCodeRequestState: .failedToRequest, $0)
            }
            throw error
        }
    }

    private func noPreAuthChallengeTokenWillArrive(
        session: RegistrationSession,
        transaction: DBWriteTransaction,
    ) {
        switch persistedState.sessionState?.pushChallengeState {
        case nil, .notRequested, .waitingForPush, .rejected:
            logger.info("No pre-auth challenge token will arrive. Noting that")
            updatePersistedSessionState(session: session, transaction) {
                $0.pushChallengeState = .ineligible
            }
        case .ineligible, .unfulfilledPush, .fulfilled:
            logger.info("No pre-auth challenge token will arrive, but we don't need to update our state")
        }
    }

    private func prepareToReceivePreAuthChallengeToken(
        session: RegistrationSession,
        transaction: DBWriteTransaction,
    ) {
        switch persistedState.sessionState?.pushChallengeState {
        case nil, .notRequested, .ineligible, .rejected:
            // It's unlikely but possible to go from ineligible -> waiting if the user denied
            // notification permissions, closed the app, re-enabled them in settings, and then
            // relaunched. It's much more likely that we'd be in the "not requested" state.
            logger.info("Started waiting for a pre-auth challenge token")
            self.updatePersistedSessionState(session: session, transaction) {
                $0.pushChallengeState = .waitingForPush(requestedAt: deps.dateProvider())
            }
        case .waitingForPush, .unfulfilledPush, .fulfilled:
            logger.info("Already waiting for a pre-auth challenge token, presumably from a prior launch")
        }

        // There is no timeout on this promise. That's deliberate. If we get a push challenge token
        // at some point, we'd like to hold onto it, even if it took awhile to arrive. Other spots
        // in the code may handle a timeout.
        Guarantee.wrapAsync { await self.deps.pushRegistrationManager.receivePreAuthChallengeToken() }
            .done(on: DispatchQueue.main) { [weak self] token in
                guard let self else { return }
                self.db.write { transaction in
                    self.didReceive(pushChallengeToken: token, for: session, transaction: transaction)
                }
            }
    }

    private func didReceive(
        pushChallengeToken: String,
        for session: RegistrationSession,
        transaction: DBWriteTransaction,
    ) {
        deps.pushRegistrationManager.clearPreAuthChallengeToken()
        logger.info("Received a push challenge token")
        updatePersistedSessionState(session: session, transaction) {
            $0.pushChallengeState = .unfulfilledPush(challengeToken: pushChallengeToken)
        }
    }

    private func attemptToFulfillAvailableChallengesWaitingIfNeeded(
        for session: RegistrationSession,
    ) async throws -> RegistrationStep {
        logger.info("Found \(session.requestedInformation.count) challenge(s)")

        var requestsPushChallenge = false
        var requestsCaptchaChallenge = false
        for challenge in session.requestedInformation {
            switch challenge {
            case .pushChallenge: requestsPushChallenge = true
            case .captcha: requestsCaptchaChallenge = true
            }
        }

        // Our first choice: a push challenge for which we already have the challenge token.
        let unfulfilledPushChallengeToken: String? = {
            switch persistedState.sessionState?.pushChallengeState {
            case nil, .notRequested, .ineligible, .waitingForPush, .fulfilled, .rejected:
                return nil
            case let .unfulfilledPush(challengeToken):
                return challengeToken
            }
        }()

        if requestsPushChallenge, let unfulfilledPushChallengeToken {
            logger.info("Attempting to fulfill push challenge with a token we already have")
            return try await submit(
                challengeFulfillment: .pushChallenge(unfulfilledPushChallengeToken),
                for: session,
            )
        }

        func waitForPushTokenChallenge(
            timeout: TimeInterval,
            failChallengeIfTimedOut: Bool,
        ) async throws -> RegistrationStep {
            logger.info("Attempting to fulfill push challenge with a token we don't have yet")
            do {
                let challengeToken = try await withUncooperativeTimeout(seconds: timeout) {
                    return await self.deps.pushRegistrationManager.receivePreAuthChallengeToken()
                }
                db.write { transaction in
                    self.didReceive(
                        pushChallengeToken: challengeToken,
                        for: session,
                        transaction: transaction,
                    )
                }
                return try await submit(
                    challengeFulfillment: .pushChallenge(challengeToken),
                    for: session,
                )
            } catch {
                switch error {
                case is UncooperativeTimeoutError where failChallengeIfTimedOut:
                    logger.warn("No challenge token received in time. Resetting")
                    db.write { self.resetSession($0) }
                    throw error
                default:
                    logger.warn("No challenge token received in time, falling back to next challenge")
                    return try await tryNonImmediatePushChallenge()
                }
            }
        }

        func tryNonImmediatePushChallenge() async throws -> RegistrationStep {
            // Our third choice: a captcha challenge
            if requestsCaptchaChallenge {
                logger.info("Showing the CAPTCHA challenge to the user")
                db.write { transaction in
                    deps.supportKeyValueStore.setLastChallengeDate(value: deps.dateProvider(), tx: transaction)
                }
                return .captchaChallenge
            }

            // Our fourth choice: a push challenge where we're still waiting for the challenge token.
            if
                requestsPushChallenge,
                let timeToWaitUntil = pushChallengeRequestDate?.addingTimeInterval(deps.timeoutProvider.pushTokenTimeout),
                deps.dateProvider() < timeToWaitUntil
            {
                let timeout = timeToWaitUntil.timeIntervalSince(deps.dateProvider())
                return try await waitForPushTokenChallenge(
                    timeout: timeout,
                    failChallengeIfTimedOut: true,
                )
            }

            // We're out of luck.
            if session.hasUnknownChallengeRequiringAppUpdate {
                logger.warn("An unknown challenge was found")
                inMemoryState.pendingCodeTransport = nil
                db.write { tx in
                    self.processSession(session, initialCodeRequestState: .failedToRequest, tx)
                }
                throw Registration.UnknownChallengeError()
            } else {
                logger.warn("Couldn't fulfill any challenges. Resetting the session")
                db.write { resetSession($0) }
                return await nextStep()
            }
        }

        // Our second choice: a very recent push challenge.
        let pushChallengeRequestDate: Date? = {
            switch persistedState.sessionState?.pushChallengeState {
            case nil, .notRequested, .ineligible, .unfulfilledPush, .fulfilled, .rejected:
                return nil
            case let .waitingForPush(requestedAt):
                return requestedAt
            }
        }()

        if
            requestsPushChallenge,
            let timeToWaitUntil = pushChallengeRequestDate?.addingTimeInterval(deps.timeoutProvider.pushTokenMinWaitTime),
            deps.dateProvider() < timeToWaitUntil
        {
            let timeout = timeToWaitUntil.timeIntervalSince(deps.dateProvider())
            return try await waitForPushTokenChallenge(timeout: timeout, failChallengeIfTimedOut: false)
        }

        // Try the next choices.
        return try await tryNonImmediatePushChallenge()
    }

    private func submit(
        challengeFulfillment fulfillment: Registration.ChallengeFulfillment,
        for session: RegistrationSession,
    ) async throws -> RegistrationStep {
        var session = session

        switch fulfillment {
        case .captcha:
            logger.info("Submitting CAPTCHA challenge fulfillment")
        case .pushChallenge:
            logger.info("Submitting push challenge fulfillment")
        }

        do {
            try await Retry.performWithBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                isRetryable: { $0.isNetworkFailureOrTimeout },
            ) {
                try await deps.sessionManager.fulfillChallenge(
                    for: &session,
                    fulfillment: fulfillment,
                    logger: logger,
                )
            }

            if sessionCanNeverRequestVerificationCode(session) {
                db.write { resetSession($0) }
                throw Registration.VerificationCodeError.providerFailure
            }

            db.write { tx in
                processSession(session, tx)
                switch fulfillment {
                case .captcha: break
                case .pushChallenge:
                    updatePersistedSessionState(session: session, tx) {
                        $0.pushChallengeState = .fulfilled
                    }
                }
            }
            return await nextStep()
        } catch where error.httpStatusCode == Registration.challengeRejectedErrorCode {
            db.write { tx in
                self.processSession(session, tx)
                self.updatePersistedSessionState(session: session, tx) {
                    $0.pushChallengeState = .rejected
                }
            }
            throw error
        } catch let error as Registration.MissingSessionError {
            db.write { self.resetSession($0) }
            throw error
        }
    }

    private func submitSessionCode(
        session: RegistrationSession,
        code: String,
    ) async -> RegistrationStep {
        var session = session

        logger.info("")

        db.write { tx in
            self.updatePersistedSessionState(session: session, tx) {
                $0.numVerificationCodeSubmissions += 1
            }
        }

        do {
            try await Retry.performWithMinimumBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                block: {
                    try await deps.sessionManager.submitVerificationCode(
                        for: &session,
                        code: code,
                        logger: logger,
                    )
                },
                onError: {
                    if $0.isNetworkFailureOrTimeout {
                        return .retryAfterBackoff()
                    }
                    if
                        let statusCode = $0.httpStatusCode,
                        let errorCode = Registration.SubmitVerificationCodeErrorCode(rawValue: statusCode),
                        errorCode == .rateLimited || errorCode == .notAllowed,
                        let timeInterval = session.nextVerificationAttempt,
                        timeInterval < Constants.autoRetryInterval,
                        let retryAfterHeader = $0.httpResponseHeaders?.retryAfterTimeInterval,
                        retryAfterHeader < Constants.autoRetryInterval
                    {
                        db.write { self.processSession(session, $0) }
                        return .retryAfterAtLeast(max(timeInterval, retryAfterHeader))
                    }
                    throw $0
                },
            )
            guard session.verified else {
                throw Registration.CodeRejectedError()
            }
            db.write { self.processSession(session, $0) }
            return await nextStep()
        } catch is Registration.CodeRejectedError {
            if session.nextVerificationAttemptDate != nil {
                db.write { self.processSession(session, $0) }
                return .verificationCodeEntry(self.verificationCodeEntryState(
                    session: session,
                    validationError: .invalidVerificationCode(invalidCode: code),
                ))
            } else {
                // Something went wrong, we can't submit again.
                db.write { self.processSession(session, initialCodeRequestState: .exhaustedCodeAttempts, $0) }
                return .showError(verificationCodeSubmissionRejectedError())
            }
        } catch let error as Registration.MissingSessionError {
            db.write { self.resetSession($0) }
            return .showError(error)
        } catch where (
            error.httpStatusCode == Registration.SubmitVerificationCodeErrorCode.notAllowed.rawValue
                || error.httpStatusCode == Registration.SubmitVerificationCodeErrorCode.rateLimited.rawValue
        ) {
            db.write { self.processSession(session, $0) }
            if session.nextVerificationAttemptDate != nil {
                return .verificationCodeEntry(verificationCodeEntryState(
                    session: session,
                    validationError: .submitCodeTimeout,
                ))
            } else {
                // Something went wrong, we can't submit again.
                return .showError(verificationCodeSubmissionRejectedError())
            }
        } catch {
            return .showError(error)
        }
    }

    private func restoreSVRMasterSecretForSessionPathReglock(
        session: RegistrationSession,
        pin: String,
        svrAuthCredential: SVRAuthCredential,
        reglockExpirationDate: Date,
        failureCount: Int,
    ) async throws -> RegistrationStep {
        logger.info("Restoring the master key from SVR to get past reglock")

        do {
            let masterKey = try await Retry.performWithBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                isRetryable: { $0.isNetworkFailureOrTimeout },
                block: {
                    return try await deps.svr.restoreMasterKey(
                        pin: pin,
                        authMethod: .svrAuth(svrAuthCredential, backup: nil),
                    )
                },
            )
            logger.info("Restored the master key from SVR; retrying registration with a reglock token")
            self.db.write { tx in
                self.updateMasterKeyAndLocalState(masterKey: masterKey, tx: tx)
                self.updatePersistedState(tx) {
                    $0.recoveredSVRMasterKey = masterKey
                    $0.hasRestoredFromSVR = true
                }
                self.updatePersistedSessionState(session: session, tx) {
                    // Now we have the state we need to get past reglock.
                    $0.reglockState = .none
                }
            }
            return await nextStep()
        } catch SVR.RestoreMasterKeyError.wrongPin(let remainingAttempts) {
            logger.warn("Wrong PIN for the SVR restore; \(remainingAttempts) attempt(s) left")
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(
                    skippability: .unskippable,
                    remainingAttempts: UInt(remainingAttempts),
                ),
                error: .wrongPin(wrongPin: pin),
                contactSupportMode: contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        } catch SVR.RestoreMasterKeyError.notFound {
            // If we are unable to talk to SVR, it got wiped, probably
            // because we used up our guesses. We can't get past reglock.
            logger.warn(
                "SVR backup is gone, so there's no way past reglock; waiting it out."
                    + " expiresIn: \(Int(reglockExpirationDate.timeIntervalSince(deps.dateProvider()))))s",
            )
            inMemoryState.pinFromUser = nil
            inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = false
            db.write { tx in
                self.updatePersistedState(tx) {
                    $0.hasGivenUpTryingToRestoreWithSVR = true
                }
                self.updatePersistedSessionState(session: session, tx) {
                    $0.reglockState = .waitingTimeout(expirationDate: reglockExpirationDate)
                }
            }
            return await nextStep()
        }
    }

    // MARK: - Signal Login Pathway

    private func setSignalLoginState(
        _ signalLoginState: InMemorySignalLoginState?,
    ) {
        inMemoryState.signalLoginState = signalLoginState
        let persistedSignalLoginState = signalLoginState?.asPersistedState
        if persistedSignalLoginState != nil || self.persistedState.signalLoginState != nil {
            deps.db.write { tx in
                updatePersistedState(tx) {
                    $0.signalLoginState = persistedSignalLoginState
                }
            }
        }
    }

    private func setSignalLoginState(
        _ signalLoginState: InMemorySignalLoginState?,
        alsoUpdating persistedState: inout PersistedState,
    ) {
        inMemoryState.signalLoginState = signalLoginState
        persistedState.signalLoginState = signalLoginState?.asPersistedState
    }

    private func nextStepForSignalLogin(_ currentState: InMemorySignalLoginState) async throws -> RegistrationStep {
        var currentState = currentState
        while true {
            let nextAction = try await _nextStepForSignalLogin(currentState)
            switch nextAction {
            case .setSignalLoginState(let newState):
                currentState = newState
                setSignalLoginState(newState)
            case .registrationStep(let result):
                return result
            case .done:
                return await nextStep()
            }
        }
    }

    private enum NextSignalLoginAction {
        case setSignalLoginState(InMemorySignalLoginState)
        case registrationStep(RegistrationStep)
        case done
    }

    private func _nextStepForSignalLogin(_ currentState: InMemorySignalLoginState) async throws -> NextSignalLoginAction {
        switch currentState {
        case .splash(let initialSelection):
            let product = try await fetchSignalLoginProduct()
            return .registrationStep(.signalLoginSplash(RegistrationSignalLoginSplashState(
                formattedPrice: product.displayPrice,
                initialSelection: initialSelection,
                goBack: { [self] in
                    setSignalLoginState(nil)
                },
                purchaseLogin: { [self] in
                    setSignalLoginState(.purchase)
                },
                useExistingLogin: { [self] in
                    setSignalLoginState(.logIn(aci: nil, aep: nil, lastAttemptError: nil))
                },
            )))

        case .purchase:
            guard BuildFlags.phoneNumberlessRegistrationCanPurchaseLogin else {
                setSignalLoginState(.splash(initialSelection: .purchaseLogin))
                throw Registration.SignalLoginPurchaseNotAllowedInBuildError()
            }
            let product = try await fetchSignalLoginProduct()
            let purchaseResult: StoreKit.Product.PurchaseResult
            do {
                purchaseResult = try await product.purchase()
            } catch StoreKitError.userCancelled, Product.PurchaseError.purchaseNotAllowed {
                return .setSignalLoginState(.splash(initialSelection: .purchaseLogin))
            } catch {
                setSignalLoginState(.splash(initialSelection: .purchaseLogin))
                throw error
            }
            let verificationResult: StoreKit.VerificationResult<StoreKit.Transaction>
            switch purchaseResult {
            case .success(let _verificationResult):
                verificationResult = _verificationResult
            case .userCancelled:
                return .setSignalLoginState(.splash(initialSelection: .purchaseLogin))
            case .pending:
                // TODO: [#less] Add support for pending purchases.
                throw OWSGenericError("purchase pending")
            @unknown default:
                throw OWSAssertionError("couldn't complete purchase due to unknown error")
            }
            // Create (and persist!) the receipt credential request context. We must
            // use the same context when retrying `createLoginReceiptCredential`
            // requests for the same `transactionId`.
            let serverParams = TSConstants.serverPublicParams()
            let receiptSerial = failIfThrows { try ReceiptSerial(contents: Randomness.generateRandomBytes(UInt(ReceiptSerial.SIZE))) }
            let receiptOperations = ClientZkReceiptOperations(serverPublicParams: serverParams)
            let requestContext = failIfThrows { try receiptOperations.createReceiptCredentialRequestContext(receiptSerial: receiptSerial) }
            let receiptLevel = fetchReceiptLevel(forTransaction: verificationResult.unsafePayloadValue)
            return .setSignalLoginState(.redeemTransaction(
                transactionId: verificationResult.unsafePayloadValue.id,
                purchaseDate: verificationResult.unsafePayloadValue.purchaseDate,
                receiptLevel: receiptLevel,
                receiptCredentialRequestContext: requestContext,
            ))

        case .redeemTransaction(let transactionId, let purchaseDate, let receiptLevel, let receiptCredentialRequestContext):
            let product = try await fetchSignalLoginProduct()
            // We've now persisted the transaction ID, so we no longer need access to
            // the payment. We do this as the first step of this state rather than the
            // last step of the prior state to ensure it happens if the app crashes
            // while it's in progress (i.e., after we call setSignalLoginState).
            if let latestTransaction = await product.latestTransaction, latestTransaction.unsafePayloadValue.id == transactionId {
                await latestTransaction.unsafePayloadValue.finish()
            }
            let receiptCredential = try await deps.serviceProvider.withUnauthService(.loginPurchase) {
                return try await $0.createLoginReceiptCredential(
                    paymentProcessor: .appleAppStore,
                    purchaseIdentifier: String(transactionId),
                    receiptCredentialRequestContext: receiptCredentialRequestContext,
                    serverParams: TSConstants.serverPublicParams(),
                    purchaseTime: purchaseDate,
                    expectedLevel: receiptLevel,
                )
            }
            // We need a durable AEP to ensure idempotency for retries when creating
            // the account. We store it in Signal Login-scoped state to avoid
            // interfering with other registration flows that store AEPs.
            let aep = deps.accountEntropyPoolGenerator()
            return .setSignalLoginState(.redeemCredential(
                aep: aep,
                receiptCredential: receiptCredential,
            ))

        case .redeemCredential(let aep, let receiptCredential):
            let serverParams = TSConstants.serverPublicParams()
            let receiptOperations = ClientZkReceiptOperations(serverPublicParams: serverParams)
            let receiptCredentialPresentation = try receiptOperations.createReceiptCredentialPresentation(receiptCredential: receiptCredential)
            let recoveryPassword = aep.getMasterKey().deriveRegistrationRecoveryPassword()
            let (accountIdentity, accountState) = try await Retry.performWithBackoff(maxAttempts: Constants.networkErrorRetries + 1) {
                return try await makeRegisterRequest(.receiptCredential(
                    receiptCredentialPresentation: receiptCredentialPresentation,
                    recoveryPassword: recoveryPassword,
                ))
            }
            return .setSignalLoginState(.reviewAndConfirmLogin(
                aep: aep,
                accountIdentity: accountIdentity,
                accountState: accountState,
            ))

        case .reviewAndConfirmLogin(let aep, let accountIdentity, let accountState):
            return .registrationStep(.reviewAndConfirmSignalLogin(RegistrationSignalLoginDetailsState(
                aci: accountIdentity.localIdentifiers.aci,
                aep: aep,
                hideBackButton: true,
                confirmLogin: { [self] in
                    exportSignalLoginState(
                        accountIdentity: accountIdentity,
                        accountState: accountState,
                        aep: aep,
                        restoreMethod: nil,
                        reglock: false,
                    )
                },
                passwordManager: { [self] in self.deps.passwordManager },
            )))

        case .logIn(let aci, let aep, let lastError):
            return .registrationStep(.promptForLogin(RegistrationSignalLoginState(
                aci: aci,
                canEditAci: !isReregisteringSignalLogin(),
                aep: aep,
                backAction: { [persistedState] () -> RegistrationSignalLoginState.BackAction in
                    if isReregisteringSignalLogin() {
                        return .exitRegistration
                    }
                    if case .manualRestore = persistedState.restoreMode {
                        return .updateStateAndGoToNextStep({ [self] in
                            setSignalLoginState(nil)
                        })
                    }
                    return .updateStateAndGoToNextStep({ [self] in
                        setSignalLoginState(.splash(initialSelection: .existingLogin))
                    })
                }(),
                lastAttemptError: lastError,
                submitLogin: { [self] newAci, newAep in
                    setSignalLoginState(.reRegister(InMemorySignalLoginState.ReRegisterState(aci: newAci, aep: newAep)))
                    return true
                },
            )))

        case .completeMfa(let state):
            let response = state.error.failureResponse
            // If we choose TOTP or can only use TOTP...
            if response.hasTotpKey, state.method == .totp || response.webAuthnParameters == nil {
                return .registrationStep(.promptForTotp(RegistrationTotpState(
                    submitCode: { [self] code in
                        setSignalLoginState(state.asReRegisterState(mfa: .totp(code: code)))
                    },
                    goBack: { [self] in
                        setSignalLoginState(state.asLogInState())
                    },
                )))
            }
            // If we chose WebAuthn or can only use WebAuthn...
            if let webAuthnParameters = response.webAuthnParameters, state.method == .webAuthn || !response.hasTotpKey {
                return .registrationStep(.promptForWebAuthn(RegistrationWebAuthnState(
                    authenticationParameters: WebAuthnAuthenticationParameters(
                        challenge: webAuthnParameters.challenge,
                        timeout: TimeInterval(webAuthnParameters.timeoutSeconds),
                        allowedCredentialIds: webAuthnParameters.allowedCredentialIds,
                    ),
                    submitResponse: { [self] response in
                        setSignalLoginState(state.asReRegisterState(mfa: .webAuthn(response: response)))
                    },
                    goBack: { [self] in
                        setSignalLoginState(state.asLogInState())
                    },
                )))
            }
            // If both are available, ask.
            if response.hasTotpKey, response.webAuthnParameters != nil {
                owsAssertDebug(state.method == nil)
                return .registrationStep(.promptForMfa(RegistrationMfaState(
                    chooseTotp: { [self] in
                        setSignalLoginState(state.asCompleteMfaState(method: .totp))
                    },
                    chooseWebAuthn: { [self] in
                        setSignalLoginState(state.asCompleteMfaState(method: .webAuthn))
                    },
                    goBack: { [self] in
                        setSignalLoginState(state.asLogInState())
                    },
                )))
            }
            // If neither is available, throw an error.
            setSignalLoginState(state.asLogInState())
            throw state.error

        case .reRegister(let state):
            let accountIdentity: AccountIdentity
            let accountState: AccountState
            let skipDeviceTransfer = { () -> Bool in
                if isReregisteringSignalLogin() {
                    return true
                }
                if persistedState.restoreMode != nil {
                    return true
                }
                return state.restoreMethod != nil
            }()
            do {
                let masterKey = state.aep.getMasterKey()
                let recoveryPassword = masterKey.deriveRegistrationRecoveryPassword()
                let reglockToken = state.reglock ? masterKey.deriveRegistrationLock() : nil
                (accountIdentity, accountState) = try await Retry.performWithBackoff(maxAttempts: Constants.networkErrorRetries + 1) {
                    return try await makeRegisterRequest(.signalLogin(
                        aci: state.aci,
                        recoveryPassword: recoveryPassword,
                        skipDeviceTransfer: skipDeviceTransfer,
                        reglockToken: reglockToken,
                        mfa: state.mfa,
                    ))
                }
            } catch is Registration.DeviceTransferPossibleError where !skipDeviceTransfer {
                return .registrationStep(.chooseRestoreMethod(RegistrationChooseRestoreMethodState(
                    restorePath: .unspecified,
                    chooseMethod: { [self] restoreMethod in
                        switch restoreMethod {
                        case .deviceTransfer:
                            setSignalLoginState(nil)
                            updateRestoreMethod(restoreMethod)
                        case .backupRestore(let restoreMethod):
                            setSignalLoginState(state.asReRegisterState(restoreMethod: restoreMethod))
                        }
                    },
                )))
            } catch is Registration.ReglockError where !state.reglock {
                return .setSignalLoginState(state.asReRegisterStateWithReglock())
            } catch let error as Registration.MfaError {
                if let mfa = state.mfa {
                    // We submitted MFA but it was rejected; show an error and try again.
                    setSignalLoginState(state.asCompleteMfaState(error: error, method: .fromRegistrationMfa(mfa)))
                    throw error
                }
                // We didn't try any MFA mechanism, but the server indicates one is
                // necessary. Ask for one and try again.
                return .setSignalLoginState(state.asCompleteMfaState(error: error, method: nil))
            } catch let error as Registration.RecoveryPasswordRejectedError {
                return .setSignalLoginState(state.asLogInState(lastAttemptError: error))
            } catch {
                // TODO: [#less] Handle other errors.
                // For other errors, show it, but don't automatically retry.
                setSignalLoginState(state.asLogInState(lastAttemptError: nil))
                throw error
            }
            exportSignalLoginState(
                accountIdentity: accountIdentity,
                accountState: accountState,
                aep: state.aep,
                restoreMethod: state.restoreMethod,
                reglock: state.reglock,
            )
            return .done
        }
    }

    private func fetchSignalLoginProduct() async throws -> StoreKit.Product {
        if let result = inMemoryState.signalLoginProduct {
            return result
        }
        let products = try await Product.products(for: ["signup"])
        guard let result = products.first else {
            throw OWSGenericError("couldn't load product: not found")
        }
        inMemoryState.signalLoginProduct = result
        return result
    }

    private func fetchReceiptLevel(forTransaction transaction: StoreKit.Transaction) -> LoginReceiptLevel {
        guard TSConstants.isUsingProductionService else {
            return .normal
        }
        if #available(iOS 16, *) {
            return transaction.environment == .sandbox ? .sandbox : .normal
        } else {
            return transaction.environmentStringRepresentation == "Sandbox" ? .sandbox : .normal
        }
    }

    /// True if we're re-registering an account that didn't have a phone number.
    private func isReregisteringSignalLogin() -> Bool {
        switch mode {
        case .reRegistering(.phoneNumberless):
            return true
        case .reRegistering(.phoneNumberfull), .registering, .changingNumber:
            return false
        }
    }

    private func exportSignalLoginState(
        accountIdentity: AccountIdentity,
        accountState: AccountState,
        aep: SignalServiceKit.AccountEntropyPool,
        restoreMethod: RegistrationRestoreMethod?,
        reglock: Bool,
    ) {
        deps.db.write { tx in
            updatePersistedState(tx) {
                setSignalLoginState(nil, alsoUpdating: &$0)
                $0.accountIdentity = accountIdentity
                $0.accountState = accountState
                $0.liveAccountEntropyPool = aep
                if $0.restoreMode != nil {
                    // Quick/Manual Restore sets restoreMethod before registering.
                } else if let restoreMethod {
                    setRestoreMethod(.backupRestore(restoreMethod), onPersistedState: &$0, inMemoryState: &inMemoryState)
                }
                $0.e164WithKnownReglockEnabled = reglock ? E164(accountIdentity.localIdentifiers.phoneNumber) : nil
            }
            // We always have an AEP when using the Signal Login pathway, so we never
            // need to pull from SVR after registering via this mechanism (even for
            // accounts with phone numbers).
            inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = false
        }
    }

    // MARK: - Profile Setup Pathway

    /// Returns the next step the user needs to go through _after_ the actual account
    /// registration or change number is complete (e.g. profile setup).
    private func nextStepForProfileSetup(
        _ accountIdentity: AccountIdentity,
    ) async throws -> RegistrationStep {
        switch mode {
        case .changingNumber(let changeNumberState):
            if let pniState = changeNumberState.pniState {
                guard
                    let newPhoneNumber = E164(accountIdentity.localIdentifiers.phoneNumber),
                    let newPni = accountIdentity.localIdentifiers.pni
                else {
                    throw OWSAssertionError("can't change number without E164/PNI")
                }
                await finalizeChangeNumberPniState(
                    changeNumberState: changeNumberState,
                    pniState: pniState,
                    aci: accountIdentity.localIdentifiers.aci,
                    newPhoneNumber: LocalIdentifiers.PhoneNumber(e164: newPhoneNumber, pni: newPni),
                )
            }
            await finish()
            return .done
        case .registering, .reRegistering:
            break
        }

        let accountState = persistedState.accountState
        let authedAccount = _authedAccount(accountIdentity: accountIdentity, accountState: accountState)

        if !inMemoryState.hasOpenedConnection {
            await deps.registrationWebSocketManager.acquireRestrictedWebSocket(chatServiceAuth: authedAccount.chatServiceAuth)
            inMemoryState.hasOpenedConnection = true
        }

        if
            shouldRestoreFromStorageServiceBeforeUpdatingSVR(),
            let restoredKey = persistedState.recoveredSVRMasterKey
        {
            // Need to preserve the key recovered by registration and use this for storage service restore
            // If already restored due to AEP change, this step will be skipped
            return try await restoreFromStorageService(
                masterKeySource: .explicit(restoredKey),
                authedAccount: authedAccount,
            )
        }

        let isBackup = persistedState.restoreMethod?.isBackup == true

        let mightHaveDataInSvr: Bool
        if let accountState {
            mightHaveDataInSvr = accountState.storageCapable
        } else {
            mightHaveDataInSvr = accountIdentity.deprecatedHasPreviouslyUsedSVR.owsFailUnwrap("must exist")
        }

        // This step is here to attempt to restore the PIN after an SMS-based registration, and then possibly
        // restore from storage service. If the user is attempting a backup restore, skip restoring from
        // SVR. We will either have a restored SVR master key from registration, or we will be using
        // the entered/generated AEP.
        // (See comment below for more details)
        if !isBackup {
            if let restoreStepNextStep = try await performSVRRestoreStepsIfNeeded(mightHaveDataInSvr: mightHaveDataInSvr, authedAccount: authedAccount) {
                return restoreStepNextStep
            }
        }

        let accountEntropyPool: SignalServiceKit.AccountEntropyPool
        if let aep = persistedState.backupKeyAccountEntropyPool {
            accountEntropyPool = aep
        } else if let aep = inMemoryState.accountEntropyPool {
            accountEntropyPool = aep
        } else if let _aep = persistedState.liveAccountEntropyPool {
            accountEntropyPool = _aep
        } else if isBackup {
            // If the user wants to restore from backup, ask for the key
            return .enterRecoveryKey(RegistrationEnterAccountEntropyPoolState(
                canShowBackButton: false,
                canShowNoKeyHelpButton: true,
            ))
        } else if let _aep = db.read(block: { tx in deps.accountKeyStore.getAccountEntropyPool(tx: tx) }) {
            accountEntropyPool = _aep
        } else {
            // If the AccountEntropyPool doesn't exist yet, create one.
            accountEntropyPool = deps.accountEntropyPoolGenerator()
            inMemoryState.accountEntropyPool = accountEntropyPool
        }

        updateLogger(masterKey: accountEntropyPool.getMasterKey())

        // ***************
        // After this point, there should be an AEP present, so the AEP should no longer
        // be sourced from InMemoryState
        // ***************

        // The user may have registered with a master key that differs from the AEP-derived master key
        // (e.g. - they previously backed up, but have done a PIN-based registratin in the interim, resulting
        // in a rotated AEP/masterKey. Because of that, if the user is restoring from backups, postpone
        // SVR backup until after registration completes. This accomplishes two things:
        // 1. Allows delaying PIN entry to post-restore in some flows, streamlining the
        //    recovery key entry -> restore confirmation -> backup restore path.
        // 2. (and more importantly) Backup restore can be a fairly long and complicated part of
        //    completing a registration. If the user quit before completion and/or otherwise abandons
        //    the registration before completing the restore, we want to make sure that SVR still holds
        //    the master key / reglock token that was used for registration.
        if !isBackup {
            if
                let backupStepNextStep = await createPinAndEnableReglockIfNeeded(
                    resetPINReminderInterval: true,
                    authedAccount: authedAccount,
                )
            {
                return backupStepNextStep
            }
        }

        // This will restore after backup, _or_ it will rotate to the new AEP derived key
        if shouldRestoreFromStorageService() {
            return try await restoreFromStorageService(
                masterKeySource: .explicit(accountEntropyPool.getMasterKey()),
                authedAccount: authedAccount,
            )
        }

        if shouldOfferOptionalUsernameSetup(authedAccount: authedAccount) {
            return .setupUsername(UsernameSelectionViewControllerState(
                reserveUsername: { usernames in
                    try await self.deps.localUsernameManager.reserveUsername(usernameCandidates: usernames)
                },
                confirmUsername: { username in
                    try await self.deps.localUsernameManager.confirmUsername(reservedUsername: username)
                    self.inMemoryState.usernameReclamationState = .reclamationAttempted
                },
                updateUsername: { _ in
                    owsFailDebug("Updating usernames from registration not currently supported")
                },
                skip: {
                    self.inMemoryState.usernameReclamationState = .reclamationAttempted
                },
                isAttemptingRecovery: false,
                existingUsername: nil,
                mode: .registration,
            ))
        }

        if
            !inMemoryState.hasProfileName,
            persistedState.restoreMethod?.backupType == nil
        {
            if let profileInfo = inMemoryState.pendingProfileInfo {
                db.write { tx in
                    _ = deps.profileManager.updateLocalProfile(
                        givenName: profileInfo.givenName,
                        familyName: profileInfo.familyName,
                        avatarData: profileInfo.avatarData,
                        authedAccount: .explicit(authedAccount),
                        tx: tx,
                    )
                }
                self.inMemoryState.hasProfileName = true
                self.inMemoryState.pendingProfileInfo = nil
                return await nextStep()
            } else {
                return .setupProfile(RegistrationProfileState(
                    discoverabilityState: accountIdentity.localIdentifiers.phoneNumber.map {
                        return RegistrationPhoneNumberDiscoverabilityState(
                            phoneNumber: $0,
                            phoneNumberDiscoverability: inMemoryState.phoneNumberDiscoverability.orDefault,
                        )
                    },
                ))
            }
        }

        if
            inMemoryState.phoneNumberDiscoverability == nil,
            let phoneNumber = accountIdentity.localIdentifiers.phoneNumber,
            persistedState.restoreMethod?.backupType == nil
        {
            return .phoneNumberDiscoverability(RegistrationPhoneNumberDiscoverabilityState(
                phoneNumber: phoneNumber,
                phoneNumberDiscoverability: inMemoryState.phoneNumberDiscoverability.orDefault,
            ))
        }

        let finalizeProgress: OWSProgressSource?
        switch await self.confirmAndRestoreFromBackupIfNeeded(
            accountEntropyPool: accountEntropyPool,
            mightHaveDataInSvr: mightHaveDataInSvr,
            authedAccount: authedAccount,
        ) {
        case .restored:
            finalizeProgress = inMemoryState.restoreFromBackupProgressSink?
                .child(for: .finishing)
                .addSource(withLabel: "", unitCount: 100)
            db.read { tx in
                loadProfileState(tx: tx)
            }
        case .stepRequired(let stepGuarantee):
            return stepGuarantee
        case .skipped:
            finalizeProgress = nil
        }

        if let localUsernameState = shouldAttemptToReclaimUsername() {
            return await reclaimUsername(
                accountIdentity: accountIdentity,
                localUsernameState: localUsernameState,
            )
        }

        // We are ready to finish! Export all state and wipe things
        // so we can re-register later if desired.
        let finalStep = {
            await self.exportAndWipeState(
                accountState: accountState,
                aep: accountEntropyPool,
                authedAccount: authedAccount,
            )
        }

        if let finalizeProgress {
            await finalizeProgress.updatePeriodically(
                estimatedTimeToCompletion: 5,
                work: finalStep,
            )
        } else {
            await finalStep()
        }
        return .done
    }

    private func _authedAccount(accountIdentity: AccountIdentity, accountState: AccountState?) -> AuthedAccount.Explicit {
        let authPassword: String
        if let accountState {
            authPassword = accountState.authPassword
        } else {
            authPassword = accountIdentity.deprecatedAuthPassword.owsFailUnwrap("must exist")
        }
        return AuthedAccount.Explicit(
            aci: accountIdentity.localIdentifiers.aci,
            accountType: accountIdentity.localIdentifiers.accountType,
            deviceId: .primary,
            authPassword: authPassword,
        )
    }

    private enum BackupResult {
        case restored
        case stepRequired(RegistrationStep)
        case skipped
    }

    private func confirmAndRestoreFromBackupIfNeeded(
        accountEntropyPool: SignalServiceKit.AccountEntropyPool,
        mightHaveDataInSvr: Bool,
        authedAccount: AuthedAccount.Explicit,
    ) async -> BackupResult {

        if
            persistedState.restoreMethod?.isBackup == true,
            !inMemoryState.hasConfirmedRestoreFromBackup
        {
            let step = await fetchBackupCdnInfo(
                accountEntropyPool: accountEntropyPool,
                authedAccount: authedAccount,
            )
            return .stepRequired(step)
        }

        if needsToRestoreBackup() {
            await self.restoreBackupIfNecessary(
                accountEntropyPool: accountEntropyPool,
                authedAccount: authedAccount,
                progress: inMemoryState.restoreFromBackupProgressSink,
            )

            return .restored
        }

        if
            persistedState.restoreMethod?.isBackup == true
        {
            // If restoring from backup, and the PIN hasn't been set,
            // read the restored PIN and skip prompting the user.
            if inMemoryState.pinFromUser == nil, inMemoryState.pinFromDisk == nil {
                deps.db.read { tx in
                    inMemoryState.pinFromDisk = deps.ows2FAManager.pinCode(tx)
                    inMemoryState.pinFromUser = inMemoryState.pinFromDisk
                }
            }
        }

        if
            let step = await createPinAndEnableReglockIfNeeded(
                resetPINReminderInterval: false,
                authedAccount: authedAccount,
            )
        {
            return .stepRequired(step)
        }

        return .skipped
    }

    // returns nil if no steps performed.
    private func performSVRRestoreStepsIfNeeded(
        mightHaveDataInSvr: Bool,
        authedAccount: AuthedAccount.Explicit,
    ) async throws -> RegistrationStep? {
        guard
            mightHaveDataInSvr,
            authedAccount.localIdentifiers.hasPhoneNumber,
            inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration,
            !persistedState.hasSkippedPinEntry,
            !persistedState.hasGivenUpTryingToRestoreWithSVR
        else {
            return nil
        }

        logger.info("")
        guard let pin = inMemoryState.pinFromUser ?? inMemoryState.pinFromDisk else {
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(
                    skippability: .canSkipAndCreateNew,
                    remainingAttempts: nil,
                ),
                error: nil,
                contactSupportMode: self.contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        }

        return try await self.restoreSVRBackupPostRegistration(pin: pin, authedAccount: authedAccount)
    }

    // returns nil if no steps performed.
    private func createPinAndEnableReglockIfNeeded(
        resetPINReminderInterval: Bool,
        authedAccount: AuthedAccount.Explicit,
    ) async -> RegistrationStep? {
        logger.info("")

        guard let phoneNumber = authedAccount.localIdentifiers.phoneNumber else {
            logger.info("not creating pin because there's no phone number")
            return nil
        }

        guard !persistedState.hasSkippedPinEntry else {
            logger.info("not creating pin because it was skipped")
            return nil
        }

        guard let pin = inMemoryState.pinFromUser ?? inMemoryState.pinFromDisk else {
            logger.info("asking to create pin")
            if let blob = inMemoryState.unconfirmedPinBlob {
                return .pinEntry(RegistrationPinState(
                    operation: .confirmingNewPin(blob),
                    error: nil,
                    contactSupportMode: self.contactSupportRegistrationPINMode(),
                    exitConfiguration: pinCodeEntryExitConfiguration(),
                ))
            } else {
                return .pinEntry(RegistrationPinState(
                    operation: .creatingNewPin,
                    error: nil,
                    contactSupportMode: self.contactSupportRegistrationPINMode(),
                    exitConfiguration: pinCodeEntryExitConfiguration(),
                ))
            }
        }

        if !inMemoryState.hasSetUpPinAndReglock {
            logger.info("setting pin")
            markPinEnabled(pin: pin, resetReminderInterval: resetPINReminderInterval)
            if let phoneNumber = E164(phoneNumber), shouldUseReglock(forPhoneNumber: phoneNumber) {
                logger.info("enabling reglock")
                markRegistrationLockEnabled()
            }
            inMemoryState.hasSetUpPinAndReglock = true
        }

        return nil
    }

    private func restoreSVRBackupPostRegistration(
        pin: String,
        authedAccount: AuthedAccount.Explicit,
    ) async throws -> RegistrationStep {
        logger.info("")

        let backupAuthMethod = SVR.AuthMethod.chatServerAuth(.explicit(authedAccount))
        let authMethod: SVR.AuthMethod
        if let svrAuthCredential = inMemoryState.svrAuthCredential {
            authMethod = .svrAuth(svrAuthCredential, backup: backupAuthMethod)
        } else {
            authMethod = backupAuthMethod
        }

        do {
            let masterKey = try await Retry.performWithBackoff(
                maxAttempts: Constants.networkErrorRetries + 1,
                isRetryable: { !($0.isPostRegDeregisteredError || $0 is SVR.RestoreMasterKeyError) },
                block: {
                    return try await deps.svr.restoreMasterKey(
                        pin: pin,
                        authMethod: authMethod,
                    )
                },
            )
            inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = false
            await db.awaitableWrite { tx in
                updatePersistedState(tx) { $0.recoveredSVRMasterKey = masterKey }
            }
            return await nextStep()
        } catch SVR.RestoreMasterKeyError.wrongPin(let remainingAttempts) {
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(
                    skippability: .canSkipAndCreateNew,
                    remainingAttempts: UInt(remainingAttempts),
                ),
                error: .wrongPin(wrongPin: pin),
                contactSupportMode: contactSupportRegistrationPINMode(),
                exitConfiguration: pinCodeEntryExitConfiguration(),
            ))
        } catch SVR.RestoreMasterKeyError.notFound {
            // If we are unable to talk to SVR, it got wiped and we can't
            // recover. Keep going like if nothing happened.
            inMemoryState.pinFromUser = nil
            inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration = false
            await db.awaitableWrite { tx in
                updatePersistedState(tx) { $0.hasGivenUpTryingToRestoreWithSVR = true }
            }
            return .pinAttemptsExhaustedWithoutReglock(
                .init(mode: .restoringBackup),
            )
        } catch where error.isNetworkFailureOrTimeout {
            throw error
        } catch where error.isPostRegDeregisteredError {
            throw await becameDeregisteredBeforeCompleting(authedAccount: authedAccount)
        } catch {
            self.inMemoryState.pinFromUser = nil
            return .pinEntry(RegistrationPinState(
                operation: .enteringExistingPin(
                    skippability: .canSkipAndCreateNew,
                    remainingAttempts: nil,
                ),
                error: .serverError,
                contactSupportMode: self.contactSupportRegistrationPINMode(),
                exitConfiguration: self.pinCodeEntryExitConfiguration(),
            ))
        }
    }

    private func markPinEnabled(pin: String, resetReminderInterval: Bool) {
        logger.info("storing pin code")
        db.write { tx in
            // TODO: Persist this in finalize().
            deps.ows2FAManager.markPinEnabled(
                pin: pin,
                resetReminderInterval: resetReminderInterval,
                tx: tx,
            )
        }
    }

    private func restoreFromStorageService(
        masterKeySource: StorageService.MasterKeySource,
        authedAccount: AuthedAccount.Explicit,
    ) async throws -> RegistrationStep {
        switch mode {
        case .registering, .reRegistering:
            break
        case .changingNumber:
            owsFail("shouldn't restore storage service during change number")
            // ...because we already have everything from storage service saved locally
        }

        do {
            try await withUncooperativeTimeout(seconds: 120) {
                try await self.deps.storageServiceManager.restoreOrCreateManifestIfNecessary(
                    authedAccount: .explicit(authedAccount),
                    masterKeySource: masterKeySource,
                )
            }
            db.read { tx in
                loadProfileState(tx: tx)
            }
            if inMemoryState.hasProfileName {
                db.write { tx in
                    scheduleReuploadProfileState(authedAccount: authedAccount, tx: tx)
                }
            }
            inMemoryState.hasRestoredFromStorageService = true
        } catch where error.isPostRegDeregisteredError {
            throw await becameDeregisteredBeforeCompleting(authedAccount: authedAccount)
        } catch {
            inMemoryState.hasSkippedRestoreFromStorageService = true
        }
        return await nextStep()
    }

    /// If we have a username/username link during registration – which we would
    /// have restored from Storage Service – attempts to "reclaim" it.
    ///
    /// When we call `POST /v1/registration` and an account already exists with
    /// our phone number, and the account has a username, the server will move
    /// the username to a "reserved" state. That gives us an opportunity to
    /// reclaim that username and have it re-added to our account, which we do
    /// by sending a "confirm username" request.
    ///
    /// In making that request we use the username we have locally (which we
    /// expect to be reserved), and the same username-link-entropy we had
    /// locally. The server will notice that we're attempting to confirm a
    /// username it moved from confirmed -> reserved, and will not rotate the
    /// username-link-handle. The end result should therefore be that we get our
    /// username back, and our username link is unaffected.
    ///
    /// - Note
    /// This method will automatically retry the "confirm username" request on
    /// network errors.
    ///
    /// - Note
    /// If the reclamation attempt fails for a non-network reason, or exhausts
    /// network retries, we will simply move on. Any further recovery will
    /// happen via the username validation job and interactive recovery flows.
    private func reclaimUsername(
        accountIdentity: AccountIdentity,
        localUsernameState: Usernames.LocalUsernameState,
    ) async -> RegistrationStep {
        do {
            try await Retry.performWithBackoff(
                maxAttempts: 3,
                isRetryable: { $0.isNetworkFailureOrTimeout },
                block: {
                    try await reclaimUsernameAttempt(localUsernameState: localUsernameState)
                },
            )
        } catch {
            logger.warn("couldn't reclaim username; giving up: \(error)")
        }

        inMemoryState.usernameReclamationState = .reclamationAttempted
        return await nextStep()
    }

    private func reclaimUsernameAttempt(
        localUsernameState: Usernames.LocalUsernameState,
    ) async throws {
        let logger = PrefixedLogger(prefix: "UsernameReclamation")

        let localUsername: String
        let localUsernameLink: Usernames.UsernameLink

        switch localUsernameState {
        case .unset, .linkCorrupted, .usernameAndLinkCorrupted:
            return
        case .available(let username, let usernameLink):
            localUsername = username
            localUsernameLink = usernameLink
        }

        let localUsernameObj = try LibSignalClient.Username(localUsername)
        let usernameCiphertext = UsernameLink.encryptUsername(
            localUsernameObj,
            existingEntropy: localUsernameLink.entropy,
        )

        let linkHandle = try await deps.serviceProvider.withAuthService(.usernames) {
            return try await $0.confirmUsername(
                localUsernameObj,
                usernameCiphertext: usernameCiphertext,
            )
        }
        guard localUsernameLink.handle == linkHandle else {
            throw OWSGenericError("confirmed username but the handle is wrong, so our username link is now corrupted")
        }
        logger.info("confirmed username")
    }

    private func markRegistrationLockEnabled() {
        self.inMemoryState.wasReglockEnabledBeforeStarting = true
        // TODO: Persist this in finalize().
        self.db.write { tx in
            self.deps.ows2FAManager.markRegistrationLockEnabled(tx)
        }
    }

    private func scheduleReuploadProfileState(authedAccount: AuthedAccount.Explicit, tx: DBWriteTransaction) {
        // if we don't have a `localGivenName`, there's nothing to upload, and trying
        // to upload would fail.

        // Note we *don't* block on the update. There's no need to block registration on
        // it completing, and if there are any errors, it's durable.
        self.deps.profileManager.scheduleReuploadLocalProfile(authedAccount: .explicit(authedAccount), tx: tx)
    }

    private func loadProfileState(tx: DBReadTransaction) {
        logger.info("")

        inMemoryState.hasProfileName = deps.profileManager.localUserProfile(tx: tx)?.hasNonEmptyFilteredGivenName == true

        inMemoryState.phoneNumberDiscoverability = deps.phoneNumberDiscoverabilityManager.phoneNumberDiscoverability(tx: tx)

        inMemoryState.usernameReclamationState = .localUsernameStateLoaded(deps.localUsernameManager.usernameState(tx: tx))
    }

    private func updatePhoneNumberDiscoverability(
        _ phoneNumberDiscoverability: PhoneNumberDiscoverability,
        authedAccount: AuthedAccount.Explicit,
    ) {
        logger.info("")

        self.inMemoryState.phoneNumberDiscoverability = phoneNumberDiscoverability

        db.write { tx in
            // We will update attributes & storage service at the end of registration.
            deps.phoneNumberDiscoverabilityManager.setPhoneNumberDiscoverability(
                phoneNumberDiscoverability,
                updateAccountAttributes: false,
                updateStorageService: false,
                authedAccount: .explicit(authedAccount),
                tx: tx,
            )
        }
    }

    private func finalizeChangeNumberPniState(
        changeNumberState: Mode.ChangeNumberState,
        pniState: Mode.ChangeNumberState.PendingPniState,
        aci: Aci,
        newPhoneNumber: LocalIdentifiers.PhoneNumber,
    ) async {
        logger.info("")

        await self.db.awaitableWrite { tx in
            self.deps.changeNumberPniManager.finalizePniIdentity(
                identityKey: pniState.pniIdentityKeyPair,
                signedPreKey: pniState.localDevicePniSignedPreKeyRecord,
                lastResortPreKey: pniState.localDevicePniPqLastResortPreKeyRecord,
                registrationId: pniState.localDevicePniRegistrationId,
                tx: tx,
            )
            self._unsafeToModify_mode = .changingNumber(self.loader.savePendingChangeNumber(
                oldState: changeNumberState,
                pniState: nil,
                transaction: tx,
            ))

            logger.info(
                """
                Recording new phone number
                localAci: \(changeNumberState.localAci),
                localE164: \(changeNumberState.oldE164.stringValue),
                serviceAci: \(aci),
                serviceE164: \(newPhoneNumber.e164),
                servicePni: \(newPhoneNumber.pni)")
                """,
            )

            self.deps.registrationStateChangeManager.didUpdateLocalPhoneNumber(
                aci: aci,
                phoneNumber: newPhoneNumber,
                tx: tx,
            )
        }
    }

    // MARK: Device Transfer

    private func shouldSkipDeviceTransfer() -> Bool {
        switch mode {
        case .registering:
            return persistedState.hasDeclinedTransfer
        case .reRegistering, .changingNumber:
            // Always skip device transfer in these modes.
            return true
        }
    }

    // MARK: - Permissions

    private func requiresSystemPermissions() async -> Bool {
        let needsContactAuthorization = deps.contactsStore.needsContactsAuthorization()
        let needsNotificationAuthorization = await deps.pushRegistrationManager.needsNotificationAuthorization()
        return needsContactAuthorization || needsNotificationAuthorization
    }

    // MARK: - Register/Change Number Requests

    /// Context necessary to invoke `makeRegisterRequest`.
    ///
    /// This is typically "what verification method should we use to prove
    /// ownership of the account?", but it also carries additional fields that
    /// are needed for each of those methods.
    private enum RegistrationContext {
        case sessionId(phoneNumber: E164, sessionId: String, reglockToken: RegistrationLock?)
        case recoveryPassword(phoneNumber: E164, recoveryPassword: RegistrationRecoveryPassword, reglockToken: RegistrationLock?)
        case signalLogin(aci: Aci, recoveryPassword: RegistrationRecoveryPassword, skipDeviceTransfer: Bool, reglockToken: RegistrationLock?, mfa: Registration.Mfa?)
        case receiptCredential(receiptCredentialPresentation: ReceiptCredentialPresentation, recoveryPassword: RegistrationRecoveryPassword)
    }

    private func makeRegisterRequest(_ registrationContext: RegistrationContext) async throws -> (AccountIdentity, AccountState) {
        logger.info("")

        switch mode {
        case .registering, .reRegistering:
            break
        case .changingNumber:
            owsFail("not supported")
        }

        db.write { tx in
            deps.registrationStateChangeManager.resetForRegistration(isPrimaryDevice: true, tx: tx)
        }

        if let registrationMessage = inMemoryState.registrationMessage {
            db.write { tx in
                deps.accountKeyStore.setAccountEntropyPool(registrationMessage.accountEntropyPool, tx: tx)
            }
        }

        let authToken = generateServerAuthToken()

        let profileKey = ProfileKey(inMemoryState.existingProfileKey.owsFailUnwrap("non-optional because OWSProfileManager generates a random key if one doesn't already exist"))

        let apnRegistrationId: RegistrationRequestFactory.ApnRegistrationId?
        if inMemoryState.existingIsManualMessageFetchEnabled {
            apnRegistrationId = nil
        } else {
            apnRegistrationId = try await fetchApnRegistrationId()
        }
        // We must set exactly one of apnRegistrationId or isManualMessageFetchEnabled.
        let isManualMessageFetchEnabled = apnRegistrationId == nil

        let aciIdentity = deps.registrationIdentityManager.generateIdentity(signedBy: getOrGenerateAciIdentityKey())
        let pniIdentity: RegistrationIdentity?

        let requestContext: RegistrationRequestFactory.CreateAccountRequestContext
        let reglockToken: RegistrationLock?
        let recoveryPassword: RegistrationRecoveryPassword?
        let skipDeviceTransfer: Bool
        switch registrationContext {
        case .sessionId(let phoneNumber, let sessionId, let _reglockToken):
            let _pniIdentity = deps.registrationIdentityManager.generateIdentity(signedBy: getOrGeneratePniIdentityKey())
            pniIdentity = _pniIdentity
            requestContext = .sessionId(
                phoneNumber: phoneNumber,
                sessionId: sessionId,
                pniPreKeyBundle: _pniIdentity.preKeyBundle,
            )
            reglockToken = _reglockToken
            recoveryPassword = inMemoryState.regRecoveryPw
            skipDeviceTransfer = shouldSkipDeviceTransfer()
        case .recoveryPassword(let phoneNumber, let _recoveryPassword, let _reglockToken):
            let _pniIdentity = deps.registrationIdentityManager.generateIdentity(signedBy: getOrGeneratePniIdentityKey())
            pniIdentity = _pniIdentity
            requestContext = .recoveryPassword(
                accountIdentifier: .phoneNumber(phoneNumber),
                recoveryPassword: _recoveryPassword,
                pniPreKeyBundle: _pniIdentity.preKeyBundle,
                mfa: nil,
            )
            reglockToken = _reglockToken
            recoveryPassword = _recoveryPassword
            skipDeviceTransfer = shouldSkipDeviceTransfer()
        case .signalLogin(let aci, let _recoveryPassword, let _skipDeviceTransfer, let _reglockToken, let mfa):
            let _pniIdentity = deps.registrationIdentityManager.generateIdentity(signedBy: getOrGeneratePniIdentityKey())
            pniIdentity = _pniIdentity
            requestContext = .recoveryPassword(
                accountIdentifier: .aci(aci),
                recoveryPassword: _recoveryPassword,
                pniPreKeyBundle: _pniIdentity.preKeyBundle,
                mfa: mfa,
            )
            reglockToken = _reglockToken
            recoveryPassword = _recoveryPassword
            skipDeviceTransfer = _skipDeviceTransfer
        case .receiptCredential(let receiptCredentialPresentation, let _recoveryPassword):
            pniIdentity = nil
            requestContext = .receiptCredential(
                receiptCredentialPresentation: receiptCredentialPresentation,
            )
            reglockToken = nil
            // Required to be provided atomically when purchasing a Signal Login.
            recoveryPassword = _recoveryPassword
            skipDeviceTransfer = false
        }

        let accountAttributes = makeAccountAttributes(
            isManualMessageFetchEnabled: isManualMessageFetchEnabled,
            aciRegistrationId: aciIdentity.registrationId,
            pniRegistrationId: pniIdentity?.registrationId,
            profileKey: profileKey,
            reglockToken: reglockToken,
            recoveryPassword: recoveryPassword,
        )
        let accountIdentityResponse = try await Service.makeCreateAccountRequest(
            requestContext,
            authPassword: authToken,
            accountAttributes: accountAttributes,
            skipDeviceTransfer: skipDeviceTransfer,
            apnRegistrationId: apnRegistrationId,
            aciPreKeyBundle: aciIdentity.preKeyBundle,
            networkManager: deps.networkManager,
            logger: logger,
        )

        // If we successfully registered, tell the old device.
        try await sendRestoreMethodIfNecessary()

        let accountIdentity = AccountIdentity(
            localIdentifiers: accountIdentityResponse.localIdentifiers,
        )
        let accountState = AccountState(
            aciIdentity: AccountState.SignalProtocolIdentity(registrationIdentity: aciIdentity),
            pniIdentity: pniIdentity.map { AccountState.SignalProtocolIdentity(registrationIdentity: $0) },
            authPassword: authToken,
            fetchesMessages: isManualMessageFetchEnabled,
            storageCapable: accountIdentityResponse.storageCapable,
        )
        return (accountIdentity, accountState)
    }

    private func getOrGenerateAciIdentityKey() -> IdentityKeyPair {
        return (
            inMemoryState.registrationMessage?.aciIdentityKeyPair
                ?? inMemoryState.existingAciIdentityKey
                ?? .generate(),
        )
    }

    private func getOrGeneratePniIdentityKey() -> IdentityKeyPair {
        switch inMemoryState.registrationMessage?.accountType {
        case .some(.phoneNumberfull(let phoneNumberState)):
            return phoneNumberState.pniIdentityKeyPair
        case .some(.phoneNumberless), .none:
            break
        }
        return inMemoryState.existingPniIdentityKey ?? .generate()
    }

    private func makeChangeNumberRequest(
        newPhoneNumber: E164,
        requestContext: RegistrationRequestFactory.ChangeNumberRequestContext,
        reglockToken: RegistrationLock?,
        changeNumberState: RegistrationCoordinatorLoaderImpl.Mode.ChangeNumberState,
    ) async throws -> AccountIdentity {
        logger.info("")

        do {
            let accountIdentityResponse = try await generatePniStateAndMakeChangeNumberRequest(
                newPhoneNumber: newPhoneNumber,
                requestContext: requestContext,
                reglockToken: reglockToken,
                changeNumberState: changeNumberState,
            )
            return AccountIdentity(
                localIdentifiers: accountIdentityResponse.localIdentifiers,
            )
        } catch
            where error.httpStatusCode == 429,
            where error is Registration.ReglockError,
            where error is Registration.SessionRejectedError,
            where error is Registration.RecoveryPasswordRejectedError
        {
            // Explicit rejection by the server, we can safely wipe our local PNI state
            // and regenerate when we retry.
            db.write { tx in
                self._unsafeToModify_mode = .changingNumber(loader.savePendingChangeNumber(
                    oldState: changeNumberState,
                    pniState: nil,
                    transaction: tx,
                ))
            }
            throw error
        } catch {
            // We don't know what went wrong, so PNI state may be set server side.
            // Don't wipe PNI state so we try and recover.
            throw error
        }
    }

    /// Send the restore method back to the other device in non-transfer restore scenarios.
    /// Device transfer is handled outside the registration flow, so sending that
    /// method is intentionally skipped here.
    private func sendRestoreMethodIfNecessary() async throws {
        let restoreMethod: QuickRestoreManager.RestoreMethodType? = switch persistedState.restoreMethod {
        case .declined: .decline
        case .localBackup: .localBackup
        case .remoteBackup: .remoteBackup
        case .deviceTransfer: nil
        case .none: nil
        }

        if
            let restoreMethod,
            let restoreMethodToken = self.inMemoryState.registrationMessage?.restoreMethodToken
        {
            try await self.deps.quickRestoreManager.reportRestoreMethodChoice(
                method: restoreMethod,
                restoreMethodToken: restoreMethodToken,
            )
        }
    }

    private func generatePniStateAndMakeChangeNumberRequest(
        newPhoneNumber: E164,
        requestContext: RegistrationRequestFactory.ChangeNumberRequestContext,
        reglockToken: RegistrationLock?,
        changeNumberState: RegistrationCoordinatorLoaderImpl.Mode.ChangeNumberState,
    ) async throws -> AccountIdentityResponse {
        logger.info("")

        let registeredState = try deps.tsAccountManager.registeredStateWithMaybeSneakyTransaction()

        let (pniParams, pniPendingState) = try await deps.changeNumberPniManager.generatePniIdentity(
            forNewE164: newPhoneNumber,
            localIdentifiers: registeredState.localIdentifiers,
            localDeviceId: changeNumberState.localDeviceId,
        )

        return try await _makeChangeNumberRequest(
            newPhoneNumber: newPhoneNumber,
            requestContext: requestContext,
            reglockToken: reglockToken,
            changeNumberState: changeNumberState,
            pniPendingState: pniPendingState,
            pniParams: pniParams,
        )
    }

    private func _makeChangeNumberRequest(
        newPhoneNumber: E164,
        requestContext: RegistrationRequestFactory.ChangeNumberRequestContext,
        reglockToken: RegistrationLock?,
        changeNumberState: RegistrationCoordinatorLoaderImpl.Mode.ChangeNumberState,
        pniPendingState: ChangePhoneNumberPni.PendingState,
        pniParams: PniDistribution.Parameters,
    ) async throws -> AccountIdentityResponse {
        logger.info("")

        // Process all messages first. The caller doesn't invoke this method when
        // "pniState" is set, and message processing is only suspended when
        // "pniState" is set. So it's safe to always wait here.
        await deps.messageProcessor.waitForFetchingAndProcessing().awaitable()

        db.write { tx in
            self._unsafeToModify_mode = .changingNumber(self.loader.savePendingChangeNumber(
                oldState: changeNumberState,
                pniState: pniPendingState.asRegPniState(),
                transaction: tx,
            ))
        }

        return try await Service.makeChangeNumberRequest(
            requestContext,
            newPhoneNumber: newPhoneNumber,
            reglockToken: reglockToken,
            pniChangeNumberParameters: pniParams,
            networkManager: deps.networkManager,
            logger: logger,
        )
    }

    private func recoverPendingPniChangeNumberState(
        changeNumberState: Mode.ChangeNumberState,
        pniState: Mode.ChangeNumberState.PendingPniState,
    ) async throws {
        logger.info("")

        let accountIdentity = try await deps.serviceProvider.withAuthService(.accounts) {
            return try await $0.getAccountIdentity()
        }

        if accountIdentity.e164 == pniState.newE164.stringValue {
            // Success! Fake us getting the success response.
            guard let pni = accountIdentity.pni else {
                throw OWSAssertionError("missing pni")
            }
            let localIdentifiers = LocalIdentifiers(
                aci: accountIdentity.aci,
                accountType: .phoneNumberfull(
                    phoneNumber: pniState.newE164.stringValue,
                    pni: pni,
                ),
            )
            let accountIdentity = AccountIdentity(localIdentifiers: localIdentifiers)
            db.write { tx in
                handleSuccessfulAccountResponse(identity: accountIdentity, tx)
            }
        } else {
            // We had an in progress change number, but we aren't on that number now.
            // Pretend it never happened.
            db.write { tx in
                _unsafeToModify_mode = .changingNumber(loader.savePendingChangeNumber(
                    oldState: changeNumberState,
                    pniState: nil,
                    transaction: tx,
                ))
            }
        }
    }

    private func handleSuccessfulAccountResponse(
        identity: AccountIdentity,
        _ transaction: DBWriteTransaction,
    ) {
        inMemoryState.session = nil
        deps.sessionManager.clearPersistedSession(transaction)
        updatePersistedState(transaction) {
            $0.accountIdentity = identity
            $0.sessionState = nil
        }
    }

    // MARK: - Becoming deregistered while registering

    private func becameDeregisteredBeforeCompleting(
        authedAccount: AuthedAccount.Explicit,
    ) async -> Registration.BecameDeregisteredError {
        logger.info("")

        switch mode {
        case .registering, .reRegistering:
            break
        case .changingNumber:
            owsFail("not supported for change number")
        }

        logger.warn("Got deregistered while completing registration; starting over with re-registration.")
        db.write { tx in
            wipePersistedState(tx)
        }

        // We just registered but couldn't finish setting up our profile. The web
        // socket should already be closed, but we need to clean up its state.
        await deps.registrationWebSocketManager.releaseRestrictedWebSocket(isRegistered: false)
        inMemoryState.hasOpenedConnection = false

        return Registration.BecameDeregisteredError(localIdentifiers: authedAccount.localIdentifiers.asReregisteringLocalIdentifiers)
    }

    // MARK: - Account objects

    private func shouldUseReglock(forPhoneNumber phoneNumber: E164) -> Bool {
        return inMemoryState.wasReglockEnabledBeforeStarting || persistedState.e164WithKnownReglockEnabled == phoneNumber
    }

    private func makeAccountAttributes(
        isManualMessageFetchEnabled: Bool,
        aciRegistrationId: UInt32,
        pniRegistrationId: UInt32?,
        profileKey: ProfileKey,
        reglockToken: RegistrationLock?,
        recoveryPassword: RegistrationRecoveryPassword?,
    ) -> AccountAttributes {
        return AccountAttributes(
            isManualMessageFetchEnabled: isManualMessageFetchEnabled,
            registrationId: aciRegistrationId,
            pniRegistrationId: pniRegistrationId,
            unidentifiedAccessKey: profileKey.deriveAccessKey().base64EncodedString(),
            unrestrictedUnidentifiedAccess: inMemoryState.allowUnrestrictedUD,
            reglockToken: reglockToken?.canonicalStringRepresentation,
            registrationRecoveryPassword: recoveryPassword?.canonicalStringRepresentation,
            encryptedDeviceName: nil, // This class only deals in primary devices, which have no name
            discoverableByPhoneNumber: inMemoryState.phoneNumberDiscoverability,
            capabilities: AccountAttributes.Capabilities(hasSVRBackups: inMemoryState.didHaveSVRBackupsPriorToReg),
        )
    }

    private func fetchApnRegistrationId() async throws -> RegistrationRequestFactory.ApnRegistrationId? {
        return try await self.deps.pushRegistrationManager.requestPushToken()
    }

    private func generateServerAuthToken() -> String {
        return Randomness.generateRandomBytes(16).hexadecimalString
    }

    struct AccountIdentity: Codable {
        let localIdentifiers: LocalIdentifiers
        /// The auth token used to communicate with the server.
        /// We create this locally and include it in the create account request,
        /// then use it to authenticate subsequent requests.
        let deprecatedAuthPassword: String?
        let deprecatedHasPreviouslyUsedSVR: Bool?

        init(localIdentifiers: LocalIdentifiers) {
            self.localIdentifiers = localIdentifiers
            self.deprecatedAuthPassword = nil
            self.deprecatedHasPreviouslyUsedSVR = nil
        }

        enum CodingKeys: String, CodingKey {
            case aci
            case e164
            case pni
            case authCredentialSalt
            case deprecatedAuthPassword = "authPassword"
            case deprecatedHasPreviouslyUsedSVR = "hasPreviouslyUsedSVR"
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let aci = Aci(fromUUID: try container.decode(UUID.self, forKey: .aci))
            let accountType: LocalIdentifiers.AccountType
            if let phoneNumber = try container.decodeIfPresent(E164.self, forKey: .e164) {
                let pni = Pni(fromUUID: try container.decode(UUID.self, forKey: .pni))
                accountType = .phoneNumberfull(phoneNumber: phoneNumber.stringValue, pni: pni)
            } else {
                let authCredentialSalt = try container.decode(AuthCredentialSalt.self, forKey: .authCredentialSalt)
                accountType = .phoneNumberless(authCredentialSalt)
            }
            self.localIdentifiers = LocalIdentifiers(aci: aci, accountType: accountType)
            self.deprecatedAuthPassword = try container.decodeIfPresent(String.self, forKey: .deprecatedAuthPassword)
            self.deprecatedHasPreviouslyUsedSVR = try container.decodeIfPresent(Bool.self, forKey: .deprecatedHasPreviouslyUsedSVR)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(self.localIdentifiers.aci.rawUUID, forKey: .aci)
            switch self.localIdentifiers.accountType {
            case .phoneNumberfull(let phoneNumber, let pni):
                try container.encode(phoneNumber, forKey: .e164)
                try container.encode(pni.owsFailUnwrap("must be present").rawUUID, forKey: .pni)
            case .phoneNumberless(let authCredentialSalt):
                try container.encode(authCredentialSalt, forKey: .authCredentialSalt)
            }
            try container.encodeIfPresent(self.deprecatedAuthPassword, forKey: .deprecatedAuthPassword)
            try container.encodeIfPresent(self.deprecatedHasPreviouslyUsedSVR, forKey: .deprecatedHasPreviouslyUsedSVR)
        }
    }

    struct AccountState: Codable {
        let aciIdentity: SignalProtocolIdentity

        let pniIdentity: SignalProtocolIdentity?

        struct SignalProtocolIdentity: Codable {
            let identityKey: IdentityKeyPairCodable
            let registrationId: UInt32
            let ecSignedPreKey: SignedPreKeyRecordCodable
            let kemLastResortPreKey: KyberPreKeyRecordCodable

            init(registrationIdentity: RegistrationIdentity) {
                self.identityKey = IdentityKeyPairCodable(registrationIdentity.preKeyBundle.identityKey)
                self.registrationId = registrationIdentity.registrationId
                self.ecSignedPreKey = SignedPreKeyRecordCodable(registrationIdentity.preKeyBundle.signedPreKey)
                self.kemLastResortPreKey = KyberPreKeyRecordCodable(registrationIdentity.preKeyBundle.lastResortPreKey)
            }

            var asRegistrationIdentity: RegistrationIdentity {
                return RegistrationIdentity(
                    registrationId: registrationId,
                    preKeyBundle: RegistrationPreKeyBundle(
                        identityKey: identityKey.wrappedValue,
                        signedPreKey: ecSignedPreKey.wrappedValue,
                        lastResortPreKey: kemLastResortPreKey.wrappedValue,
                    ),
                )
            }
        }

        let authPassword: String

        let fetchesMessages: Bool

        let storageCapable: Bool
    }

    // MARK: - Step State Generation Helpers

    private func chooseRestoreMethodState(restorePath: RegistrationStep.RestorePath) -> RegistrationChooseRestoreMethodState {
        return RegistrationChooseRestoreMethodState(
            restorePath: restorePath,
            chooseMethod: { [self] in self.updateRestoreMethod($0) },
        )
    }

    private enum RemoteValidationError {
        case invalidE164(RegistrationPhoneNumberViewState.ValidationError.InvalidE164)
        case rateLimited(RegistrationPhoneNumberViewState.ValidationError.RateLimited)

        func asViewStateError() -> RegistrationPhoneNumberViewState.ValidationError {
            switch self {
            case let .invalidE164(error):
                return .invalidE164(error)
            case let .rateLimited(error):
                return .rateLimited(error)
            }
        }
    }

    private func phoneNumberEntryState(
        validationError: RemoteValidationError? = nil,
    ) -> RegistrationPhoneNumberViewState {
        switch mode {
        case .registering:
            return .registration(.initialRegistration(.init(
                previouslyEnteredE164: persistedState.e164,
                validationError: validationError?.asViewStateError(),
                canExitRegistration: canExitRegistrationFlow().canExit,
            )))
        case .reRegistering(let state):
            return .registration(.reregistration(RegistrationPhoneNumberViewState.Reregistration(
                localPhoneNumber: state.phoneNumber,
                validationError: validationError?.asViewStateError(),
                canExitRegistration: canExitRegistrationFlow().canExit,
            )))
        case .changingNumber(let state):
            var rateLimitedError: RegistrationPhoneNumberViewState.ValidationError.RateLimited?
            switch validationError {
            case .none:
                break
            case .rateLimited(let error):
                rateLimitedError = error
            case .invalidE164(let invalidE164Error):
                return .changingNumber(.initialEntry(.init(
                    oldE164: state.oldE164,
                    newE164: inMemoryState.changeNumberProspectiveE164,
                    hasConfirmed: inMemoryState.changeNumberProspectiveE164 != nil,
                    invalidE164Error: invalidE164Error,
                )))
            }
            if let newE164 = inMemoryState.changeNumberProspectiveE164 {
                return .changingNumber(.confirmation(.init(
                    oldE164: state.oldE164,
                    newE164: newE164,
                    rateLimitedError: rateLimitedError,
                )))
            } else {
                return .changingNumber(.initialEntry(.init(
                    oldE164: state.oldE164,
                    newE164: nil,
                    hasConfirmed: false,
                    invalidE164Error: nil,
                )))
            }
        }
    }

    private func verificationCodeEntryState(
        session: RegistrationSession,
        validationError: RegistrationVerificationValidationError? = nil,
    ) -> RegistrationVerificationState {
        let exitConfiguration: RegistrationVerificationState.ExitConfiguration
        if canExitRegistrationFlow().canExit {
            switch mode {
            case .registering:
                exitConfiguration = .noExitAllowed
            case .reRegistering:
                exitConfiguration = .exitReRegistration
            case .changingNumber:
                exitConfiguration = .exitChangeNumber
            }
        } else {
            exitConfiguration = .noExitAllowed
        }

        let canChangeE164: Bool
        switch mode {
        case .reRegistering:
            canChangeE164 = false
        case .registering, .changingNumber:
            canChangeE164 = true
        }

        return RegistrationVerificationState(
            e164: session.e164,
            nextSMSDate: session.nextSMSDate,
            nextCallDate: session.nextCallDate,
            nextVerificationAttemptDate: session.nextVerificationAttemptDate,
            canChangeE164: canChangeE164,
            // TODO[Registration]: pass up the number directly here, and test for it.
            showHelpText: (persistedState.sessionState?.numVerificationCodeSubmissions ?? 0) >= 3,
            validationError: validationError,
            exitConfiguration: exitConfiguration,
        )
    }

    private func pinCodeEntryExitConfiguration() -> RegistrationPinState.ExitConfiguration {
        guard canExitRegistrationFlow().canExit else {
            return .noExitAllowed
        }
        switch mode {
        case .registering:
            return .noExitAllowed
        case .reRegistering:
            return .exitReRegistration
        case .changingNumber:
            return .exitChangeNumber
        }
    }

    private func contactSupportRegistrationPINMode() -> ContactSupportActionSheet.EmailFilter.RegistrationPINMode {
        switch getPathway() {
        case .opening, .quickRestore, .manualRestore, .signalLogin:
            owsFailBeta("Should not be asking for PIN during opening path.")
            return .v2WithUnknownReglockState
        case .svrAuthCredential, .svrAuthCredentialCandidates, .registrationRecoveryPassword:
            if
                let e164 = persistedState.e164,
                e164 == persistedState.e164WithKnownReglockEnabled
            {
                return .v2WithReglockRegRecovery
            }
            return .v2WithUnknownReglockState
        case .session:
            return .v2WithReglock
        case .profileSetup:
            // If they are in profile setup that means they
            // would have gotten past reglock already.
            return .v2NoReglock
        }
    }

    private var reglockTimeoutAcknowledgeAction: RegistrationReglockTimeoutAcknowledgeAction {
        switch mode {
        case .registering: return .resetPhoneNumber
        case .reRegistering, .changingNumber:
            if canExitRegistrationFlow().canExit {
                return .close
            } else {
                return .none
            }
        }
    }

    private func verificationCodeSubmissionRejectedError() -> Registration.VerificationCodeError {
        switch persistedState.sessionState?.initialCodeRequestState {
        case
            .none,
            .neverRequested,
            .failedToRequest,
            .permanentProviderFailure,
            .transientProviderFailure,
            .smsTransportFailed:
            return .wrongCode
        case .exhaustedCodeAttempts, .requested:
            return .tooManyAttempts
        }
    }

    private func shouldAttemptToReclaimUsername() -> Usernames.LocalUsernameState? {
        switch mode {
        case .registering, .reRegistering:
            switch inMemoryState.usernameReclamationState {
            case .localUsernameStateNotLoaded, .reclamationAttempted:
                return nil
            case .localUsernameStateLoaded(let localUsernameState):
                return localUsernameState
            }
        case .changingNumber:
            return nil
        }
    }

    private func shouldOfferOptionalUsernameSetup(authedAccount: AuthedAccount.Explicit) -> Bool {
        guard
            !authedAccount.localIdentifiers.hasPhoneNumber,
            !(persistedState.restoreMethod?.isBackup == true),
            let localUsernameState = shouldAttemptToReclaimUsername(),
            localUsernameState.isExplicitlyUnset
        else {
            return false
        }
        return true
    }

    private func shouldRestoreFromStorageServiceBeforeUpdatingSVR() -> Bool {
        switch mode {
        case .registering, .reRegistering:
            return !inMemoryState.hasRestoredFromStorageService
                && !inMemoryState.hasSkippedRestoreFromStorageService
                && !inMemoryState.shouldRestoreSVRMasterKeyAfterRegistration
                && persistedState.restoreMethod?.backupType == nil
        case .changingNumber:
            return false
        }
    }

    private func shouldRestoreFromStorageService() -> Bool {
        switch mode {
        case .registering, .reRegistering:
            return !inMemoryState.hasRestoredFromStorageService
                && !inMemoryState.hasSkippedRestoreFromStorageService
                && persistedState.restoreMethod?.backupType == nil
        case .changingNumber:
            return false
        }
    }

    /// Any path that results in registration with an old AEP that doesn't go
    /// through the backup restore needs to handle this. Note that the SVRB
    /// restore doesn't need to succeed here, but we do need to persist that a
    /// restore is needed to ensure the restore happens before the first backup.
    ///
    /// Registration paths to consider:
    /// | Registration path | SVRB action |
    /// |---|---|
    /// | re-registration | **Scheduled fetch needed** |
    /// | basic reg - backup restore | Fetched during restore |
    /// | basic reg - transfer | none |
    /// | basic reg - skip restore | New AEP, no fetch needed |
    /// | manual restore - backup restore | Fetched during restore |
    /// | manual restore - skip restore | **Scheduled fetch needed** |
    /// | quick restore - backup restore | Fetched during restore |
    /// | quick restore - transfer | none |
    /// | quick restore - skip restore | **Scheduled fetch needed** |
    private func needsToScheduleRestoreFromSVRB() -> Bool {
        switch mode {
        case .reRegistering:
            return true
        case .registering:
            return
                persistedState.restoreMode != nil &&
                persistedState.restoreMethod == .declined
        case .changingNumber:
            return false
        }
    }

    // MARK: - Exit

    private enum RegExitState {
        case allowed(shouldWipeState: Bool)
        case notAllowed

        var canExit: Bool {
            switch self {
            case .allowed:
                return true
            case .notAllowed:
                return false
            }
        }
    }

    private func canExitRegistrationFlow() -> RegExitState {
        switch mode {
        case .registering:
            // If we had a bug that puts you into the reg flow despite being registered,
            // we make that bug worse by keeping you in the reg flow forever. So allow
            // exiting only if the reg state was registered. Doing so should wipe your state.
            guard inMemoryState.tsRegistrationState?.isRegistered == true else {
                return .notAllowed
            }
            return .allowed(shouldWipeState: true)
        case .reRegistering:
            if persistedState.accountIdentity != nil {
                // If you already have an accountIdentity, we've created an account, and we
                // should see this registration attempt to its completion.
                return .notAllowed
            }
            // Wipe if you were previously registered, so we don't send you here
            // on every app launch. If you were deregistered, we _want_ to send
            // you here by default and save your progress, so don't wipe state.
            return .allowed(shouldWipeState: inMemoryState.tsRegistrationState?.isRegistered == true || inMemoryState.signalLoginState != nil)
        case .changingNumber(let state):
            return state.pniState == nil ? .allowed(shouldWipeState: true) : .notAllowed
        }
    }

    // MARK: - Constants

    enum Constants {
        static let persistedStateKey = "state"

        // how many times we will retry network errors.
        static let networkErrorRetries = 1

        // If a request that can be retried has a timeout below this
        // threshold, we will auto-retry it.
        // (e.g. you try sending an sms code and the nextSMS is less than this.)
        static let autoRetryInterval: TimeInterval = 0.5

        // If we have a PIN and SVR master key locally (only possible for re-registration)
        // then we reuse it to register. We make the user guess the PIN before proceeding,
        // though. This is how many tries they have before we wipe our local state and make
        // them go through re-registration.
        static let maxLocalPINGuesses: UInt = 10
    }
}

extension Error {

    fileprivate var isPostRegDeregisteredError: Bool {
        switch self {
        case is NotRegisteredError:
            return true
        case let error as OWSHTTPError where error.responseStatusCode == 401:
            return true
        default:
            return false
        }
    }
}

private enum InMemorySignalLoginState {
    /// The user chose "Register Without Number", but they haven't yet chosen to
    /// purchase a new Signal Login or use an existing Signal Login.
    case splash(initialSelection: RegistrationSignalLoginSelection)

    /// The user chose to purchase a new Signal Login, so we must present the
    /// StoreKit interface for completing a purchase. This state transitions
    /// back to `splash` if the user cancels the purchase. This state
    /// transitions to `redeemTransaction` if the purchase is successful.
    case purchase

    /// We've successfully completed a purchase, and now we need to anonymously
    /// and durably redeem it for a receipt credential. This state transitions
    /// to `redeemCredential`.
    case redeemTransaction(
        transactionId: StoreKit.Transaction.ID,
        purchaseDate: Date,
        receiptLevel: LoginReceiptLevel,
        receiptCredentialRequestContext: ReceiptCredentialRequestContext,
    )

    /// We have a receipt credential, and we need to redeem it for an account.
    /// This state transitions to the account setup process (i.e., it sets
    /// `accountIdentity` to the result from creating the account).
    case redeemCredential(
        aep: SignalServiceKit.AccountEntropyPool,
        receiptCredential: ReceiptCredential,
    )

    case reviewAndConfirmLogin(
        aep: SignalServiceKit.AccountEntropyPool,
        accountIdentity: RegistrationCoordinatorImpl.AccountIdentity,
        accountState: RegistrationCoordinatorImpl.AccountState,
    )

    /// The user chose to use an existing Signal Login.
    case logIn(
        aci: Aci?,
        aep: SignalServiceKit.AccountEntropyPool?,
        lastAttemptError: Error?,
    )

    /// The server requires MFA to succeed before proceeding.
    case completeMfa(CompleteMfaState)

    struct CompleteMfaState {
        let aci: Aci
        let aep: SignalServiceKit.AccountEntropyPool
        let restoreMethod: RegistrationRestoreMethod?
        let reglock: Bool
        let error: Registration.MfaError
        var method: MfaMethod?

        func asCompleteMfaState(method: MfaMethod) -> InMemorySignalLoginState {
            var result = self
            result.method = method
            return .completeMfa(result)
        }

        func asReRegisterState(mfa: Registration.Mfa) -> InMemorySignalLoginState {
            return .reRegister(InMemorySignalLoginState.ReRegisterState(
                aci: aci,
                aep: aep,
                restoreMethod: restoreMethod,
                reglock: reglock,
                mfa: mfa,
            ))
        }

        func asLogInState() -> InMemorySignalLoginState {
            return .logIn(aci: aci, aep: aep, lastAttemptError: nil)
        }
    }

    enum MfaMethod {
        case totp
        case webAuthn

        static func fromRegistrationMfa(_ mfa: Registration.Mfa) -> Self {
            switch mfa {
            case .totp:
                return .totp
            case .webAuthn:
                return .webAuthn
            }
        }
    }

    /// The user submitted their existing Signal Login.
    case reRegister(ReRegisterState)

    struct ReRegisterState {
        let aci: Aci
        let aep: SignalServiceKit.AccountEntropyPool
        var restoreMethod: RegistrationRestoreMethod?
        var reglock: Bool = false
        var mfa: Registration.Mfa?

        func asCompleteMfaState(error: Registration.MfaError, method: MfaMethod?) -> InMemorySignalLoginState {
            return .completeMfa(CompleteMfaState(
                aci: aci,
                aep: aep,
                restoreMethod: restoreMethod,
                reglock: reglock,
                error: error,
                method: method,
            ))
        }

        func asReRegisterState(restoreMethod: RegistrationRestoreMethod) -> InMemorySignalLoginState {
            return _asReRegisterState {
                $0.restoreMethod = restoreMethod
            }
        }

        func asReRegisterStateWithReglock() -> InMemorySignalLoginState {
            return _asReRegisterState {
                $0.reglock = true
            }
        }

        private func _asReRegisterState(_ applyChanges: (inout Self) -> Void) -> InMemorySignalLoginState {
            var result = self
            applyChanges(&result)
            return .reRegister(result)
        }

        func asLogInState(lastAttemptError: (any Error)?) -> InMemorySignalLoginState {
            return .logIn(aci: aci, aep: aep, lastAttemptError: lastAttemptError)
        }
    }

    init(persistedState: PersistedSignalLoginState) {
        switch persistedState {
        case .purchase:
            self = .purchase
        case .redeemTransaction(let state):
            self = .redeemTransaction(
                transactionId: state.transactionId,
                purchaseDate: state.purchaseDate,
                receiptLevel: state.receiptLevel.wrappedValue,
                receiptCredentialRequestContext: state.receiptCredentialRequestContext.wrappedValue,
            )
        case .redeemCredential(let state):
            self = .redeemCredential(
                aep: state.aep,
                receiptCredential: state.receiptCredential.wrappedValue,
            )
        case .reviewAndConfirmLogin(let state):
            self = .reviewAndConfirmLogin(
                aep: state.aep,
                accountIdentity: state.accountIdentity,
                accountState: state.accountState,
            )
        }
    }

    var asPersistedState: PersistedSignalLoginState? {
        switch self {
        case .splash:
            return nil
        case .purchase:
            return .purchase
        case .redeemTransaction(let transactionId, let purchaseDate, let receiptLevel, let receiptCredentialRequestContext):
            return .redeemTransaction(PersistedSignalLoginState.RedeemTransaction(
                transactionId: transactionId,
                purchaseDate: purchaseDate,
                receiptLevel: CodableLoginReceiptLevel(wrappedValue: receiptLevel),
                receiptCredentialRequestContext: ByteArrayCodable(receiptCredentialRequestContext),
            ))
        case .redeemCredential(let aep, let receiptCredential):
            return .redeemCredential(PersistedSignalLoginState.RedeemCredential(
                aep: aep,
                receiptCredential: ByteArrayCodable(receiptCredential),
            ))
        case .reviewAndConfirmLogin(let aep, let accountIdentity, let accountState):
            return .reviewAndConfirmLogin(PersistedSignalLoginState.ReviewAndConfirmLogin(
                aep: aep,
                accountIdentity: accountIdentity,
                accountState: accountState,
            ))
        case .logIn:
            return nil
        case .completeMfa:
            return nil
        case .reRegister:
            return nil
        }
    }
}

enum PersistedSignalLoginState: Codable {
    case purchase

    case redeemTransaction(RedeemTransaction)

    struct RedeemTransaction: Codable {
        let transactionId: StoreKit.Transaction.ID
        let purchaseDate: Date
        let receiptLevel: CodableLoginReceiptLevel
        let receiptCredentialRequestContext: ByteArrayCodable<ReceiptCredentialRequestContext>
    }

    case redeemCredential(RedeemCredential)

    struct RedeemCredential: Codable {
        let aep: SignalServiceKit.AccountEntropyPool
        let receiptCredential: ByteArrayCodable<ReceiptCredential>
    }

    case reviewAndConfirmLogin(ReviewAndConfirmLogin)

    struct ReviewAndConfirmLogin: Codable {
        let aep: SignalServiceKit.AccountEntropyPool
        let accountIdentity: RegistrationCoordinatorImpl.AccountIdentity
        let accountState: RegistrationCoordinatorImpl.AccountState
    }
}

enum CodableLoginReceiptLevel: Int64, Codable {
    case normal = 0
    case sandbox = 1

    init(wrappedValue: LoginReceiptLevel) {
        switch wrappedValue {
        case .normal: self = .normal
        case .sandbox: self = .sandbox
        }
    }

    var wrappedValue: LoginReceiptLevel {
        switch self {
        case .normal: .normal
        case .sandbox: .sandbox
        }
    }
}
