//
// Copyright 2019 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Contacts
import Foundation
import LibSignalClient

extension Notification.Name {
    public static let syncManagerConfigurationSyncDidComplete = Notification.Name("OWSSyncManagerConfigurationSyncDidCompleteNotification")
    public static let syncManagerKeysSyncDidComplete = Notification.Name("OWSSyncManagerKeysSyncDidCompleteNotification")
}

// MARK: -

public protocol SyncManager {

    func sendConfigurationSyncMessage(tx: DBWriteTransaction)

    func sendInitialSyncRequestsAwaitingCreatedThreadOrdering(timeoutSeconds: TimeInterval) -> Promise<[String]>

    func sendAllSyncRequestMessagesIfNecessary() -> Promise<Void>
    func sendAllSyncRequestMessages(timeout: TimeInterval) -> Promise<Void>

    func processIncomingConfigurationSyncMessage(_ syncMessage: SSKProtoSyncMessageConfiguration, transaction: DBWriteTransaction)
    func processIncomingContactsSyncMessage(_ syncMessage: SSKProtoSyncMessageContacts, transaction: DBWriteTransaction)

    func syncAllContacts() async throws
    func syncAllContactsIfFullSyncRequested() async throws

    func sendFetchLatestProfileSyncMessage(tx: DBWriteTransaction)
    func sendFetchLatestStorageManifestSyncMessage(tx: DBWriteTransaction)
    func sendFetchLatestSubscriptionStatusSyncMessage(tx: DBWriteTransaction)

    func sendKeysSyncMessage(tx: DBWriteTransaction)
    func processIncomingKeysSyncMessage(_ syncMessage: SSKProtoSyncMessageKeys, transaction: DBWriteTransaction)
    func sendKeysSyncRequestMessage(transaction: DBWriteTransaction)

    func processIncomingFetchLatestSyncMessage(_ syncMessage: SSKProtoSyncMessageFetchLatest, transaction: DBWriteTransaction)
    func processIncomingMessageRequestResponseSyncMessage(
        _ syncMessage: SSKProtoSyncMessageMessageRequestResponse,
        timestamp: UInt64,
        localIdentifiers: LocalIdentifiers,
        tx: DBWriteTransaction,
    )
    func sendMessageRequestResponseSyncMessage(
        forThread thread: TSThread,
        timestamp: UInt64,
        responseType: OutgoingMessageRequestResponseSyncMessage.ResponseType,
        tx: DBWriteTransaction,
    )
}

// MARK: -

public class SyncManagerImpl: SyncManager {
    private static let keyValueStore = NewKeyValueStore(collection: "kTSStorageManagerOWSSyncManagerCollection")

    private let contactSyncQueue = ConcurrentTaskQueue(concurrentLimit: 1)

    private let appReadiness: AppReadiness

    public init(appReadiness: AppReadiness) {
        self.appReadiness = appReadiness
        appReadiness.runNowOrWhenMainAppDidBecomeReadyAsync {
            self.addObservers()

            if TSAccountManagerObjcBridge.isRegisteredWithMaybeTransaction {
                if TSAccountManagerObjcBridge.isPrimaryDeviceWithMaybeTransaction {
                    // syncAllContactsIfNecessary will skip if nothing has changed,
                    // so this won't yield redundant traffic.
                    self.syncAllContactsIfNecessaryTask(fullSyncRequested: false)
                } else {
                    self.sendAllSyncRequestMessagesIfNecessary().catch { (_ error: Error) in
                        Logger.error("Error: \(error).")
                    }
                }
            }
        }
    }

    private func addObservers() {
        NotificationCenter.default.addObserver(self, selector: #selector(signalAccountsDidChange(_:)), name: .OWSContactsManagerSignalAccountsDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(registrationStateDidChange(_:)), name: RegistrationStateChangeNotifications.registrationStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willEnterForeground(_:)), name: .OWSApplicationWillEnterForeground, object: nil)
    }

    private func syncAllContactsIfNecessaryTask(fullSyncRequested: Bool) {
        Task { @MainActor in
            do {
                if fullSyncRequested {
                    try await self.syncAllContactsIfFullSyncRequested()
                } else {
                    try await self.syncAllContactsIfNecessary()
                }
            } catch {
                Logger.debug("Failed to sync contacts: \(error)")
            }
        }
    }

    // MARK: - Notifications

    @objc
    private func signalAccountsDidChange(_ notification: AnyObject) {
        syncAllContactsIfNecessaryTask(fullSyncRequested: false)
    }

    @objc
    private func registrationStateDidChange(_ notification: AnyObject) {
        syncAllContactsIfNecessaryTask(fullSyncRequested: false)
    }

    @objc
    private func willEnterForeground(_ notification: AnyObject) {
        syncAllContactsIfNecessaryTask(fullSyncRequested: true)
    }

    // MARK: - Configuration Sync

    public func sendConfigurationSyncMessage(tx: DBWriteTransaction) {
        let linkPreviewSettingsStore = DependenciesBridge.shared.linkPreviewSettingStore
        let messageSenderJobQueue = SSKEnvironment.shared.messageSenderJobQueueRef
        let preferences = SSKEnvironment.shared.preferencesRef
        let receiptManager = OWSReceiptManager.self
        let threadStore = ThreadStoreImpl()
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        let typingIndicatorManager = SSKEnvironment.shared.typingIndicatorsRef

        guard let registeredState = try? tsAccountManager.registeredState(tx: tx) else {
            return
        }

        let localThread = threadStore.getOrCreateLocalThread(localIdentifiers: registeredState.localIdentifiers, tx: tx)
        let linkPreviews = linkPreviewSettingsStore.areLinkPreviewsEnabled(tx: tx)
        let readReceipts = receiptManager.areReadReceiptsEnabled(transaction: tx)
        let sealedSenderIndicators = preferences.shouldShowUnidentifiedDeliveryIndicators(transaction: tx)
        let typingIndicators = typingIndicatorManager.areTypingIndicatorsEnabled()

        let configurationSyncMessage = OutgoingConfigurationSyncMessage(
            localThread: localThread,
            areReadReceiptsEnabled: readReceipts,
            showUnidentifiedDeliveryIndicators: sealedSenderIndicators,
            showTypingIndicators: typingIndicators,
            sendLinkPreviews: linkPreviews,
            provisioningVersion: LinkingProvisioningMessage.Constants.provisioningVersion,
            tx: tx,
        )
        let preparedMessage = PreparedOutgoingMessage.preprepared(
            transientMessageWithoutAttachments: configurationSyncMessage,
        )

        messageSenderJobQueue.add(message: preparedMessage, transaction: tx)
    }

    // MARK: - Constants

    private enum Constants {
        static let lastContactSyncKey = "kTSStorageManagerOWSSyncManagerLastMessageKey"
        static let fullSyncRequestIdKey = "FullSyncRequestId"
        static let syncRequestedAppVersionKey = "SyncRequestedAppVersion"
    }

    // MARK: - Sync Requests

    public func sendAllSyncRequestMessagesIfNecessary() -> Promise<Void> {
        return Promise.wrapAsync { try await self._sendAllSyncRequestMessages(onlyIfNecessary: true) }
    }

    public func sendAllSyncRequestMessages(timeout: TimeInterval) -> Promise<Void> {
        return Promise.wrapAsync { try await self._sendAllSyncRequestMessages(onlyIfNecessary: false) }.timeout(seconds: timeout, substituteValue: ())
    }

    private func _sendAllSyncRequestMessages(onlyIfNecessary: Bool) async throws {
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        _ = try tsAccountManager.registeredStateWithMaybeSneakyTransaction()

        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let completionGuarantees = await databaseStorage.awaitableWrite { transaction -> [Guarantee<Notification>] in
            let currentAppVersion = AppVersionImpl.shared.currentAppVersion
            let syncRequestedAppVersion = {
                Self.keyValueStore.fetchValue(
                    String.self,
                    forKey: Constants.syncRequestedAppVersionKey,
                    tx: transaction,
                )
            }

            // If we don't need to send sync messages, don't send them.
            if onlyIfNecessary, currentAppVersion == syncRequestedAppVersion() {
                return []
            }

            // Otherwise, send them & mark that we sent them for this app version.
            self.sendSyncRequestMessage(.blocked, transaction: transaction)
            self.sendSyncRequestMessage(.configuration, transaction: transaction)
            self.sendSyncRequestMessage(.contacts, transaction: transaction)
            self.sendSyncRequestMessage(.keys, transaction: transaction)

            Self.keyValueStore.writeValue(
                currentAppVersion,
                forKey: Constants.syncRequestedAppVersionKey,
                tx: transaction,
            )

            return [
                NotificationCenter.default.observe(once: .incomingContactSyncDidComplete),
                NotificationCenter.default.observe(once: .syncManagerConfigurationSyncDidComplete),
                NotificationCenter.default.observe(once: BlockingManager.blockedSyncDidComplete),
                NotificationCenter.default.observe(once: .syncManagerKeysSyncDidComplete),
            ]
        }
        for completionGuarantee in completionGuarantees {
            _ = await completionGuarantee.awaitable()
        }
    }

    public func sendKeysSyncMessage(tx: DBWriteTransaction) {
        let accountKeyStore = DependenciesBridge.shared.accountKeyStore
        let messageSenderJobQueue = SSKEnvironment.shared.messageSenderJobQueueRef
        let threadStore = ThreadStoreImpl()
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager

        guard let registeredState = try? tsAccountManager.registeredState(tx: tx), registeredState.isPrimary else {
            Logger.warn("Can't sync keys from unregistered or non-primary device!")
            return
        }

        let localThread = threadStore.getOrCreateLocalThread(
            localIdentifiers: registeredState.localIdentifiers,
            tx: tx,
        )

        guard let accountEntropyPool = accountKeyStore.getAccountEntropyPool(tx: tx) else {
            owsFailDebug("must have AEP for sync message")
            return
        }

        let mrbk = accountKeyStore.getOrGenerateMediaRootBackupKey(tx: tx)

        let syncKeysMessage = OutgoingKeysSyncMessage(
            localThread: localThread,
            accountEntropyPool: accountEntropyPool,
            mediaRootBackupKey: mrbk,
            tx: tx,
        )
        let preparedMessage = PreparedOutgoingMessage.preprepared(
            transientMessageWithoutAttachments: syncKeysMessage,
        )
        messageSenderJobQueue.add(message: preparedMessage, transaction: tx)
    }

    public func processIncomingKeysSyncMessage(_ syncMessage: SSKProtoSyncMessageKeys, transaction: DBWriteTransaction) {
        guard !DependenciesBridge.shared.tsAccountManager.registrationState(tx: transaction).isRegisteredPrimaryDevice else {
            return owsFailDebug("Key sync messages should only be processed on linked devices")
        }

        do {
            try DependenciesBridge.shared.svr.storeKeys(
                fromKeysSyncMessage: syncMessage,
                authedAccount: .implicit,
                tx: transaction,
            )
        } catch {
            switch error {
            case .missingAep:
                Logger.warn("Key sync messages missing aep")
            case .missingMrbk:
                Logger.warn("Key sync messages missing media root backup key")
            }
        }

        transaction.addSyncCompletion {
            NotificationCenter.default.postOnMainThread(name: .syncManagerKeysSyncDidComplete, object: nil)
        }
    }

    public func sendKeysSyncRequestMessage(transaction: DBWriteTransaction) {
        sendSyncRequestMessage(.keys, transaction: transaction)
    }

    public func processIncomingFetchLatestSyncMessage(
        _ syncMessage: SSKProtoSyncMessageFetchLatest,
        transaction: DBWriteTransaction,
    ) {
        switch syncMessage.unwrappedType {
        case .unknown:
            owsFailDebug("Unknown fetch latest type")
        case .localProfile:
            let pendingTask = MessageReceiver.buildPendingTask()
            Task {
                defer { pendingTask.complete() }
                do {
                    _ = try await SSKEnvironment.shared.profileManagerRef.fetchLocalUsersProfile(authedAccount: .implicit)
                } catch {
                    Logger.error("Failed to fetch local user profile: \(error)")
                }
            }
        case .storageManifest:
            let storageServiceManager = SSKEnvironment.shared.storageServiceManagerRef
            transaction.addSyncCompletion {
                Task {
                    do {
                        try await storageServiceManager.restoreOrCreateManifestIfNecessary(
                            authedAccount: .implicit,
                            masterKeySource: .implicit,
                        )
                    } catch {
                        Logger.warn("couldn't fetch or restore: \(error)")
                    }
                }
            }
        case .subscriptionStatus:
            Logger.warn("Ignoring subscription status update fetch-latest sync message.")
        }
    }

    public func processIncomingMessageRequestResponseSyncMessage(
        _ syncMessage: SSKProtoSyncMessageMessageRequestResponse,
        timestamp: UInt64,
        localIdentifiers: LocalIdentifiers,
        tx transaction: DBWriteTransaction,
    ) {
        enum MessageRequestResponseThread {
            case groupThread(TSGroupThread)
            case contactThread(Aci, TSContactThread)
        }
        let thread = { () -> MessageRequestResponseThread? in
            if
                let groupIdData = syncMessage.groupID,
                let groupId = try? GroupIdentifier(contents: groupIdData)
            {
                return TSGroupThread
                    .fetchThread(forGroupId: groupId, tx: transaction)
                    .map({ .groupThread($0) })
            }
            if
                let threadAci = Aci.parseFrom(
                    serviceIdBinary: syncMessage.threadAciBinary,
                    serviceIdString: syncMessage.threadAci,
                )
            {
                return TSContactThread
                    .getWithContactAddress(SignalServiceAddress(threadAci), transaction: transaction)
                    .map({ .contactThread(threadAci, $0) })
            }
            return nil
        }()
        guard let thread else {
            return owsFailDebug("message request response couldn't find thread")
        }

        let blockingManager = SSKEnvironment.shared.blockingManagerRef
        let hidingManager = DependenciesBridge.shared.recipientHidingManager
        let profileManager = SSKEnvironment.shared.profileManagerRef
        let recipientFetcher = DependenciesBridge.shared.recipientFetcher
        let threadDeletionManager = DependenciesBridge.shared.threadDeletionManager

        var shouldAccept = false
        var shouldDelete = false
        var shouldBlock = false
        var shouldSpam = false
        switch syncMessage.type {
        case .accept:
            shouldAccept = true
        case .delete:
            shouldDelete = true
        case .block:
            shouldBlock = true
        case .blockAndDelete:
            shouldDelete = true
            shouldBlock = true
        case .spam:
            shouldSpam = true
        case .blockAndSpam:
            shouldBlock = true
            shouldSpam = true
        case .unknown, .none:
            owsFailDebug("unexpected message request response type")
        }

        switch thread {
        case .groupThread(let thread):
            let groupRecord = GroupStore().fetchGroup(forGroupIdData: thread.groupId, tx: transaction)
            guard var groupRecord else {
                owsFailDebug("can't fetch GroupRecord that must exist for GroupThread")
                break
            }
            if shouldAccept {
                blockingManager.removeBlockedGroup(&groupRecord, wasLocallyInitiated: false, tx: transaction)
                profileManager.addGroupToProfileWhitelist(
                    &groupRecord,
                    userProfileWriter: .syncMessage,
                    tx: transaction,
                )
            }
            if shouldBlock {
                blockingManager.addBlockedGroup(
                    &groupRecord,
                    blockedAt: BlockedTimestamp(clamping: timestamp),
                    blockMode: .syncMessage,
                    tx: transaction,
                )
            }
            if shouldSpam {
                TSInfoMessage(thread: thread, messageType: .reportedSpam).anyInsert(transaction: transaction)
            }
            if shouldDelete {
                threadDeletionManager.deleteThreads(
                    [thread],
                    sendDeleteForMeSyncMessage: false,
                    updateStorageService: false,
                    localIdentifiers: localIdentifiers,
                    tx: transaction,
                )
            }
        case .contactThread(let aci, let thread):
            var recipient = recipientFetcher.fetchOrCreate(serviceId: aci, tx: transaction)
            if shouldAccept {
                blockingManager.removeBlockedRecipient(&recipient, wasLocallyInitiated: false, tx: transaction)
                /// When we accept a message request on a linked device, we unhide the
                /// message sender. We will eventually also learn about the unhide via a
                /// StorageService contact sync, since the linked device should mark
                /// unhidden in StorageService. But it doesn't hurt to get ahead of the game
                /// and unhide here.
                hidingManager.removeHiddenRecipient(&recipient, wasLocallyInitiated: false, tx: transaction)
                profileManager.addRecipientToProfileWhitelist(&recipient, userProfileWriter: .syncMessage, tx: transaction)
            }
            if shouldBlock {
                if localIdentifiers.contains(serviceId: aci) {
                    owsFailDebug("ignoring request to block note to self from sync message")
                } else {
                    blockingManager.addBlockedRecipient(
                        &recipient,
                        blockedAt: BlockedTimestamp(clamping: timestamp),
                        blockMode: .syncMessage,
                        tx: transaction,
                    )
                }
            }
            if shouldSpam {
                TSInfoMessage(thread: thread, messageType: .reportedSpam).anyInsert(transaction: transaction)
            }
            if shouldDelete {
                threadDeletionManager.deleteThreads(
                    [thread],
                    sendDeleteForMeSyncMessage: false,
                    updateStorageService: false,
                    localIdentifiers: localIdentifiers,
                    tx: transaction,
                )
            }
        }
    }

    public func sendMessageRequestResponseSyncMessage(
        forThread thread: TSThread,
        timestamp: UInt64,
        responseType: OutgoingMessageRequestResponseSyncMessage.ResponseType,
        tx transaction: DBWriteTransaction,
    ) {
        Logger.info("")

        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        guard let registeredState = try? tsAccountManager.registeredState(tx: transaction) else {
            owsFailDebug("Unexpectedly tried to send sync message before registration.")
            return
        }

        let localThread = TSContactThread.getOrCreateThread(
            withContactAddress: registeredState.localIdentifiers.aciAddress,
            transaction: transaction,
        )

        let syncMessageRequestResponse = OutgoingMessageRequestResponseSyncMessage(
            localThread: localThread,
            messageRequestThread: thread,
            timestamp: timestamp,
            responseType: responseType,
            tx: transaction,
        )
        let preparedMessage = PreparedOutgoingMessage.preprepared(
            transientMessageWithoutAttachments: syncMessageRequestResponse,
        )
        SSKEnvironment.shared.messageSenderJobQueueRef.add(message: preparedMessage, transaction: transaction)
    }

    // MARK: - Contact Sync

    public func syncAllContacts() async throws {
        owsAssertDebug(canSendContactSyncMessage())
        try await syncContacts(mode: .allSignalAccounts)
    }

    fileprivate func syncAllContactsIfNecessary() async throws {
        owsAssertDebug(CurrentAppContext().isMainApp)
        try await syncContacts(mode: .allSignalAccountsIfChanged)
    }

    public func syncAllContactsIfFullSyncRequested() async throws {
        owsAssertDebug(CurrentAppContext().isMainApp)
        try await syncContacts(mode: .allSignalAccountsIfFullSyncRequested)
    }

    private enum ContactSyncMode {
        case allSignalAccounts
        case allSignalAccountsIfChanged
        case allSignalAccountsIfFullSyncRequested
    }

    private func canSendContactSyncMessage() -> Bool {
        guard appReadiness.isAppReady else {
            return false
        }
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        guard tsAccountManager.registrationStateWithMaybeSneakyTransaction.isRegisteredPrimaryDevice else {
            return false
        }
        return true
    }

    private func syncContacts(mode: ContactSyncMode) async throws {
        guard canSendContactSyncMessage() else {
            throw OWSGenericError("Not ready to sync contacts.")
        }

        try await contactSyncQueue.runWithThrowingTask {
            try await self._syncContacts(mode: mode)
        }
    }

    private func _syncContacts(mode: ContactSyncMode) async throws {
        // Don't bother sending sync messages with the same data as the last
        // successfully sent contact sync message.
        let opportunistic = mode == .allSignalAccountsIfChanged

        if CurrentAppContext().isNSE {
            // If a full sync is specifically requested in the NSE, mark it so that the
            // main app can send that request the next time in runs.
            if mode == .allSignalAccounts {
                await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { tx in
                    Self.keyValueStore.writeValue(UUID().uuidString, forKey: Constants.fullSyncRequestIdKey, tx: tx)
                }
            }
            return
        }

        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let recipientStore = RecipientStore()
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager

        let hasAnyLinkedDevice = try databaseStorage.read { tx in
            let registeredState = try tsAccountManager.registeredState(tx: tx)
            let localIdentifiers = registeredState.localIdentifiers
            let localRecipient = recipientStore.fetchRecipient(serviceId: localIdentifiers.aci, transaction: tx)
            return (localRecipient?.deviceIds ?? []).count >= 2
        }

        // Don't bother building the message if nobody will receive it. If a new
        // device is linked, they will request a re-send.
        guard hasAnyLinkedDevice else {
            return
        }

        let localThread = try await databaseStorage.awaitableWrite { tx in
            let localIdentifiers = try tsAccountManager.registeredState(tx: tx).localIdentifiers
            return TSContactThread.getOrCreateThread(withContactAddress: localIdentifiers.aciAddress, transaction: tx)
        }

        let result = try databaseStorage.read { tx in
            let localIdentifiers = try tsAccountManager.registeredState(tx: tx).localIdentifiers
            return try buildContactSyncMessage(in: localThread, mode: mode, localIdentifiers: localIdentifiers, tx: tx)
        }
        guard let result else {
            return
        }

        let messageHash: Data
        do {
            messageHash = try Cryptography.computeSHA256DigestOfFile(at: result.syncFileUrl)
        } catch {
            owsFailDebug("Error: \(error).")
            throw OWSError(error: .contactSyncFailed, description: "Could not sync contacts.", isRetryable: false)
        }

        // If the NSE requested a sync and the main app does an opportunistic sync,
        // we should send that request since we've been given a strong signal that
        // someone is waiting to receive this message.
        if opportunistic, result.fullSyncRequestId == nil, messageHash == result.previousMessageHash {
            return
        }

        let dataSource = DataSourcePath(fileUrl: result.syncFileUrl, ownership: .owned)

        let attachmentUploadManager = DependenciesBridge.shared.attachmentUploadManager
        let uploadResult = try await attachmentUploadManager.uploadTransientAttachment(dataSource: dataSource)
        let message = databaseStorage.read { tx in
            return OWSSyncContactsMessage(uploadedAttachment: uploadResult, localThread: localThread, tx: tx)
        }

        let preparedMessage = PreparedOutgoingMessage.preprepared(contactSyncMessage: message)
        try await databaseStorage.awaitableWrite { tx in
            return SSKEnvironment.shared.messageSenderJobQueueRef.add(
                .promise,
                message: preparedMessage,
                limitToCurrentProcessLifetime: true,
                transaction: tx,
            )
        }.awaitable()

        await databaseStorage.awaitableWrite { tx in
            Self.keyValueStore.writeValue(messageHash, forKey: Constants.lastContactSyncKey, tx: tx)
            self.clearFullSyncRequestId(ifMatches: result.fullSyncRequestId, tx: tx)
        }
    }

    private struct BuildContactSyncMessageResult {
        var syncFileUrl: URL
        var fullSyncRequestId: String?
        var previousMessageHash: Data?
    }

    private func buildContactSyncMessage(
        in thread: TSThread,
        mode: ContactSyncMode,
        localIdentifiers: LocalIdentifiers,
        tx: DBReadTransaction,
    ) throws -> BuildContactSyncMessageResult? {
        // Check if there's a pending request from the NSE. Any full sync in the
        // main app can clear this flag, even if it's not started in response to
        // calling syncAllContactsIfFullSyncRequested.
        let fullSyncRequestId = Self.keyValueStore.fetchValue(String.self, forKey: Constants.fullSyncRequestIdKey, tx: tx)

        // However, only syncAllContactsIfFullSyncRequested-initiated requests
        // should be skipped if there's no request.
        if mode == .allSignalAccountsIfFullSyncRequested, fullSyncRequestId == nil {
            return nil
        }

        guard
            let syncFileUrl = ContactSyncAttachmentBuilder.buildAttachmentFile(
                contactsManager: SSKEnvironment.shared.contactManagerImplRef,
                localIdentifiers: localIdentifiers,
                tx: tx,
            )
        else {
            owsFailDebug("Failed to serialize contacts sync message.")
            throw OWSError(error: .contactSyncFailed, description: "Could not sync contacts.", isRetryable: false)
        }
        return BuildContactSyncMessageResult(
            syncFileUrl: syncFileUrl,
            fullSyncRequestId: fullSyncRequestId,
            previousMessageHash: Self.keyValueStore.fetchValue(Data.self, forKey: Constants.lastContactSyncKey, tx: tx),
        )
    }

    private func clearFullSyncRequestId(ifMatches requestId: String?, tx: DBWriteTransaction) {
        guard let requestId else {
            return
        }
        let storedRequestId = Self.keyValueStore.fetchValue(String.self, forKey: Constants.fullSyncRequestIdKey, tx: tx)
        // If the requestId we just finished matches the one in the database, we've
        // fulfilled the contract with the NSE. If the NSE triggers *another* sync
        // while this is outstanding, the match will fail, and we'll kick off
        // another sync at the next opportunity.
        if storedRequestId == requestId {
            Self.keyValueStore.removeValue(forKey: Constants.fullSyncRequestIdKey, tx: tx)
        }
    }

    // MARK: - Fetch Latest

    public func sendFetchLatestProfileSyncMessage(tx: DBWriteTransaction) {
        _sendFetchLatestSyncMessage(type: .localProfile, tx: tx)
    }

    public func sendFetchLatestStorageManifestSyncMessage(tx: DBWriteTransaction) {
        _sendFetchLatestSyncMessage(type: .storageManifest, tx: tx)
    }

    public func sendFetchLatestSubscriptionStatusSyncMessage(tx: DBWriteTransaction) {
        _sendFetchLatestSyncMessage(type: .subscriptionStatus, tx: tx)
    }

    private func _sendFetchLatestSyncMessage(type: OutgoingFetchLatestSyncMessage.FetchType, tx: DBWriteTransaction) {
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        guard let registeredState = try? tsAccountManager.registeredState(tx: tx) else {
            Logger.warn("Tried to send sync message before registration.")
            return
        }

        let thread = TSContactThread.getOrCreateThread(
            withContactAddress: registeredState.localIdentifiers.aciAddress,
            transaction: tx,
        )

        let fetchLatestSyncMessage = OutgoingFetchLatestSyncMessage(localThread: thread, fetchType: type, tx: tx)
        let preparedMessage = PreparedOutgoingMessage.preprepared(
            transientMessageWithoutAttachments: fetchLatestSyncMessage,
        )
        SSKEnvironment.shared.messageSenderJobQueueRef.add(message: preparedMessage, transaction: tx)
    }

    public func processIncomingConfigurationSyncMessage(_ syncMessage: SSKProtoSyncMessageConfiguration, transaction: DBWriteTransaction) {
        if syncMessage.hasReadReceipts {
            SSKEnvironment.shared.receiptManagerRef.setAreReadReceiptsEnabled(syncMessage.readReceipts, transaction: transaction)
        }
        if syncMessage.hasUnidentifiedDeliveryIndicators {
            let updatedValue = syncMessage.unidentifiedDeliveryIndicators
            SSKEnvironment.shared.preferencesRef.setShouldShowUnidentifiedDeliveryIndicators(updatedValue, transaction: transaction)
        }
        if syncMessage.hasTypingIndicators {
            SSKEnvironment.shared.typingIndicatorsRef.setTypingIndicatorsEnabled(value: syncMessage.typingIndicators, transaction: transaction)
        }
        if syncMessage.hasLinkPreviews {
            let linkPreviewSettingStore = DependenciesBridge.shared.linkPreviewSettingStore
            linkPreviewSettingStore.setAreLinkPreviewsEnabled(syncMessage.linkPreviews, tx: transaction)
        }
        transaction.addSyncCompletion {
            NotificationCenter.default.postOnMainThread(name: .syncManagerConfigurationSyncDidComplete, object: nil)
        }
    }

    public func processIncomingContactsSyncMessage(_ syncMessage: SSKProtoSyncMessageContacts, transaction: DBWriteTransaction) {
        guard
            syncMessage.blob.hasCdnNumber,
            let cdnKey = syncMessage.blob.cdnKey?.nilIfEmpty,
            let encryptionKey = syncMessage.blob.key?.nilIfEmpty,
            let attachmentKey = try? AttachmentKey(combinedKey: encryptionKey),
            let digest = syncMessage.blob.digest?.nilIfEmpty,
            syncMessage.blob.hasSize
        else {
            owsFailDebug("failed to create attachment download info from incoming contacts sync message")
            return
        }
        SSKEnvironment.shared.smJobQueuesRef.incomingContactSyncJobQueue.add(
            cdnNumber: syncMessage.blob.cdnNumber,
            cdnKey: cdnKey,
            attachmentKey: attachmentKey,
            digest: digest,
            plaintextLength: syncMessage.blob.size,
            isComplete: syncMessage.isComplete,
            tx: transaction,
        )
    }

    public func sendInitialSyncRequestsAwaitingCreatedThreadOrdering(timeoutSeconds: TimeInterval) -> Promise<[String]> {
        Logger.info("")
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        guard tsAccountManager.registrationStateWithMaybeSneakyTransaction.isRegistered else {
            return Promise(error: OWSAssertionError("Unexpectedly tried to send sync request before registration."))
        }

        SSKEnvironment.shared.databaseStorageRef.asyncWrite { transaction in
            self.sendSyncRequestMessage(.blocked, transaction: transaction)
            self.sendSyncRequestMessage(.configuration, transaction: transaction)
            self.sendSyncRequestMessage(.contacts, transaction: transaction)
        }

        let notificationsPromise: Promise<([(threadUniqueId: String, sortOrder: UInt32)], Void, Void)> = Promise.when(
            fulfilled:
            NotificationCenter.default.observe(once: .incomingContactSyncDidComplete).map { $0.insertedThreads }.timeout(seconds: timeoutSeconds, substituteValue: []),
            NotificationCenter.default.observe(once: .syncManagerConfigurationSyncDidComplete).asVoid().timeout(seconds: timeoutSeconds),
            NotificationCenter.default.observe(once: BlockingManager.blockedSyncDidComplete).asVoid().timeout(seconds: timeoutSeconds),
        )

        return notificationsPromise.map { insertedThreads, _, _ -> [String] in
            return insertedThreads.sorted(by: { $0.sortOrder < $1.sortOrder }).map({ $0.threadUniqueId })
        }
    }

    private func sendSyncRequestMessage(
        _ requestType: SSKProtoSyncMessageRequestType,
        transaction: DBWriteTransaction,
    ) {
        switch requestType {
        case .unknown:
            owsFailDebug("should not request unknown")
        case .contacts:
            Logger.info("contacts")
        case .blocked:
            Logger.info("blocked")
        case .configuration:
            Logger.info("configuration")
        case .keys:
            Logger.info("keys")
        }

        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        guard let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction() else {
            owsFailDebug("Unexpectedly tried to send sync request before registration.")
            return
        }

        guard !registeredState.isPrimary else {
            owsFailDebug("Sync request should only be sent from a linked device")
            return
        }

        let thread = TSContactThread.getOrCreateThread(
            withContactAddress: registeredState.localIdentifiers.aciAddress,
            transaction: transaction,
        )

        let syncRequestMessage = OutgoingRequestSyncMessage(localThread: thread, requestType: requestType, tx: transaction)
        let preparedMessage = PreparedOutgoingMessage.preprepared(
            transientMessageWithoutAttachments: syncRequestMessage,
        )
        SSKEnvironment.shared.messageSenderJobQueueRef.add(message: preparedMessage, transaction: transaction)
    }
}

// MARK: -

private extension Notification {
    var insertedThreads: [(threadUniqueId: String, sortOrder: UInt32)] {
        return userInfo?[IncomingContactSyncJobQueue.Constants.insertedThreads] as! [(threadUniqueId: String, sortOrder: UInt32)]
    }
}
