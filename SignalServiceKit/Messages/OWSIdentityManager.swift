//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import CryptoKit
public import LibSignalClient

public enum IdentityManagerError: Error {
    case identityKeyMismatchForOutgoingMessage
}

public protocol OWSIdentityManager {
    func libSignalStore(for identity: OWSIdentity, tx: DBReadTransaction) throws -> IdentityStore
    func groupContainsUnverifiedMember(_ groupUniqueID: String, tx: DBReadTransaction) -> Bool
    func fireIdentityStateChangeNotification(after tx: DBWriteTransaction)

    func recipientIdentity(for address: SignalServiceAddress, tx: DBReadTransaction) -> OWSRecipientIdentity?
    func recipientIdentity(for recipientUniqueId: RecipientUniqueId, tx: DBReadTransaction) -> OWSRecipientIdentity?
    func removeRecipientIdentity(for recipientUniqueId: RecipientUniqueId, tx: DBWriteTransaction)

    func generateNewIdentityKeyPair() -> IdentityKeyPair

    /// The local identity key for the given identity type, if present.
    func identityKeyPair(for identity: OWSIdentity, tx: DBReadTransaction) -> IdentityKeyPair?
    /// Set the local identity key for the given identity type.
    func setIdentityKeyPair(_ keyPair: IdentityKeyPair?, for identity: OWSIdentity, tx: DBWriteTransaction)

    /// The raw data of the `IdentityKey` for the given address, if known.
    func identityKey(for address: SignalServiceAddress, tx: DBReadTransaction) -> Data?
    /// The `IdentityKey` for the given service ID, if known.
    func identityKey(for serviceId: ServiceId, tx: DBReadTransaction) throws -> IdentityKey?

    @discardableResult
    func saveIdentityKey(
        _ identityKey: Data,
        for serviceId: ServiceId,
        shouldUpdateStorageService: Bool,
        tx: DBWriteTransaction,
    ) -> Result<IdentityChange, RecipientIdError>

    func insertIdentityChangeInfoMessage(for serviceId: ServiceId, wasIdentityVerified: Bool, tx: DBWriteTransaction)
    func insertSessionSwitchoverEvent(for recipient: SignalRecipient, phoneNumber: String?, tx: DBWriteTransaction)

    func untrustedIdentityForSending(
        to address: SignalServiceAddress,
        untrustedThreshold: Date?,
        tx: DBReadTransaction,
    ) -> OWSRecipientIdentity?

    func tryToSyncQueuedVerificationStates()

    func verificationState(for address: SignalServiceAddress, tx: DBReadTransaction) -> VerificationState
    func setVerificationState(
        _ verificationState: VerificationState,
        of identityKey: Data,
        for address: SignalServiceAddress,
        isUserInitiatedChange: Bool,
        tx: DBWriteTransaction,
    ) -> ChangeVerificationStateResult

    func processIncomingVerifiedProto(_ verified: SSKProtoVerified, tx: DBWriteTransaction) throws

    func shouldSharePhoneNumber(with serviceId: ServiceId, tx: DBReadTransaction) -> Bool
    func setShouldSharePhoneNumber(with recipient: Aci, tx: DBWriteTransaction)
    func clearShouldSharePhoneNumber(with recipient: Aci, tx: DBWriteTransaction)
    func clearShouldSharePhoneNumberForEveryone(tx: DBWriteTransaction)

    func batchUpdateIdentityKeys(for serviceIds: [ServiceId]) async throws
}

extension OWSIdentityManager {
    @discardableResult
    public func saveIdentityKey(
        _ identityKey: IdentityKey,
        for serviceId: ServiceId,
        shouldUpdateStorageService: Bool,
        tx: DBWriteTransaction,
    ) -> Result<IdentityChange, RecipientIdError> {
        return saveIdentityKey(
            identityKey.publicKey.keyBytes,
            for: serviceId,
            shouldUpdateStorageService: shouldUpdateStorageService,
            tx: tx,
        )
    }
}

public enum TSMessageDirection {
    case incoming
    case outgoing
}

public enum ChangeVerificationStateResult {
    case error
    case redundant
    case success
}

private extension TSMessageDirection {
    init(_ direction: Direction) {
        switch direction {
        case .receiving:
            self = .incoming
        case .sending:
            self = .outgoing
        }
    }
}

extension OWSIdentity: CustomStringConvertible {
    public var description: String {
        switch self {
        case .aci:
            return "ACI"
        case .pni:
            return "PNI"
        }
    }
}

public class IdentityStore: IdentityKeyStore {
    private let identityManager: OWSIdentityManagerImpl
    private let identityKeyPair: IdentityKeyPair
    private let fetchLocalRegistrationId: (DBWriteTransaction) -> UInt32

    fileprivate init(
        identityManager: OWSIdentityManagerImpl,
        identityKeyPair: IdentityKeyPair,
        fetchLocalRegistrationId: @escaping (DBWriteTransaction) -> UInt32,
    ) {
        self.identityManager = identityManager
        self.identityKeyPair = identityKeyPair
        self.fetchLocalRegistrationId = fetchLocalRegistrationId
    }

    public func identityKeyPair(context: StoreContext) throws -> IdentityKeyPair {
        return identityKeyPair
    }

    public func localRegistrationId(context: StoreContext) throws -> UInt32 {
        return fetchLocalRegistrationId(context.asTransaction)
    }

    public func saveIdentity(
        _ identityKey: IdentityKey,
        for address: ProtocolAddress,
        context: StoreContext,
    ) throws -> IdentityChange {
        try identityManager.saveIdentityKey(
            identityKey,
            for: address.serviceId,
            shouldUpdateStorageService: true,
            tx: context.asTransaction,
        ).get()
    }

    public func isTrustedIdentity(
        _ identityKey: IdentityKey,
        for address: ProtocolAddress,
        direction: Direction,
        context: StoreContext,
    ) throws -> Bool {
        return try identityManager.isTrustedIdentityKey(
            identityKey,
            serviceId: address.serviceId,
            direction: TSMessageDirection(direction),
            tx: context.asTransaction,
        )
    }

    public func identity(for address: ProtocolAddress, context: StoreContext) throws -> LibSignalClient.IdentityKey? {
        return try identityManager.identityKey(for: address.serviceId, tx: context.asTransaction)
    }

    public func recordReceivedIdentity(
        _ identity: IdentityKey,
        for address: ProtocolAddress,
        context: StoreContext,
    ) throws {
        identityManager.recordReceivedIdentityKey(identity, for: address.serviceId, tx: context.asTransaction)
    }
}

extension NSNotification.Name {
    // This notification will be fired whenever identities are created
    // or their verification state changes.
    public static let identityStateDidChange = Notification.Name("kNSNotificationNameIdentityStateDidChange")
}

extension OWSIdentityManagerImpl {
    public enum Constants {
        // The canonical key includes 32 bytes of identity material plus one byte specifying the key type
        static let identityKeyLength = 33

        // Cryptographic operations do not use the "type" byte of the identity key, so, for legacy reasons we store just
        // the identity material.
        fileprivate static let storedIdentityKeyLength = 32

        /// Don't trust an identity for sending to unless they've been around for at least this long.
        public static let defaultUntrustedInterval: TimeInterval = 5
    }
}

private extension OWSIdentity {
    var persistenceKey: String {
        switch self {
        case .aci:
            return "TSStorageManagerIdentityKeyStoreIdentityKey"
        case .pni:
            return "TSStorageManagerIdentityKeyStorePNIIdentityKey"
        }
    }
}

extension OWSIdentityManagerImpl: RecipientMergeApplier {}

public class OWSIdentityManagerImpl: OWSIdentityManager {
    private let appReadiness: AppReadiness
    private let db: any DB
    private let messageSenderJobQueue: MessageSenderJobQueue
    private let networkManager: NetworkManager
    private let notificationPresenter: any NotificationPresenter
    private let ownIdentityKeyValueStore: NewKeyValueStore
    private let pniProtocolStore: SignalProtocolStore
    private let profileManager: ProfileManager
    private let queuedVerificationStateSyncMessagesKeyValueStore: NewKeyValueStore
    private let recipientStore: RecipientStore
    private let recipientFetcher: RecipientFetcher
    private let recipientIdFinder: RecipientIdFinder
    private let sessionStore: SessionStore
    private let shareMyPhoneNumberStore: NewKeyValueStore
    private let storageServiceManager: StorageServiceManager
    private let tsAccountManager: TSAccountManager

    init(
        appReadiness: AppReadiness,
        db: any DB,
        messageSenderJobQueue: MessageSenderJobQueue,
        networkManager: NetworkManager,
        notificationPresenter: any NotificationPresenter,
        pniProtocolStore: SignalProtocolStore,
        profileManager: ProfileManager,
        recipientStore: RecipientStore,
        recipientFetcher: RecipientFetcher,
        recipientIdFinder: RecipientIdFinder,
        sessionStore: SessionStore,
        storageServiceManager: StorageServiceManager,
        tsAccountManager: TSAccountManager,
    ) {
        self.appReadiness = appReadiness
        self.db = db
        self.messageSenderJobQueue = messageSenderJobQueue
        self.networkManager = networkManager
        self.notificationPresenter = notificationPresenter
        self.ownIdentityKeyValueStore = NewKeyValueStore(collection: "TSStorageManagerIdentityKeyStoreCollection")
        self.pniProtocolStore = pniProtocolStore
        self.profileManager = profileManager
        self.queuedVerificationStateSyncMessagesKeyValueStore = NewKeyValueStore(collection: "OWSIdentityManager_QueuedVerificationStateSyncMessages")
        self.recipientStore = recipientStore
        self.recipientFetcher = recipientFetcher
        self.recipientIdFinder = recipientIdFinder
        self.sessionStore = sessionStore
        self.shareMyPhoneNumberStore = NewKeyValueStore(collection: "OWSIdentityManager.shareMyPhoneNumberStore")
        self.storageServiceManager = storageServiceManager
        self.tsAccountManager = tsAccountManager

    }

    public func libSignalStore(for identity: OWSIdentity, tx: DBReadTransaction) throws -> IdentityStore {
        guard let identityKeyPair = self.identityKeyPair(for: identity, tx: tx) else {
            throw OWSAssertionError("no identity key pair for \(identity)")
        }
        guard self.tsAccountManager.getRegistrationId(for: identity, tx: tx) != nil else {
            throw OWSAssertionError("no registrationId for \(identity)")
        }
        return IdentityStore(
            identityManager: self,
            identityKeyPair: identityKeyPair,
            fetchLocalRegistrationId: { [tsAccountManager] in
                guard let registrationId = tsAccountManager.getRegistrationId(for: identity, tx: $0) else {
                    owsFail("Missing registrationId for \(identity)")
                }
                return registrationId
            },
        )
    }

    public func groupContainsUnverifiedMember(_ groupUniqueID: String, tx: DBReadTransaction) -> Bool {
        return OWSRecipientIdentity.groupContainsUnverifiedMember(groupUniqueID, transaction: tx)
    }

    public func fireIdentityStateChangeNotification(after tx: DBWriteTransaction) {
        tx.addSyncCompletion {
            NotificationCenter.default.postOnMainThread(name: .identityStateDidChange, object: nil)
        }
    }

    // MARK: - Fetching

    public func recipientIdentity(for address: SignalServiceAddress, tx: DBReadTransaction) -> OWSRecipientIdentity? {
        guard let recipientIdResult = recipientIdFinder.recipientUniqueId(for: address, tx: tx) else {
            return nil
        }
        switch recipientIdResult {
        case .failure(.mustNotUsePniBecauseAciExists):
            // If we pretend as though this identity doesn't exist, we'll get an error
            // when we try to send a message, we'll retry, and then we'll correctly
            // send to the ACI.
            return nil
        case .success(let recipientUniqueId):
            return recipientIdentity(for: recipientUniqueId, tx: tx)
        }
    }

    public func recipientIdentity(for recipientUniqueId: RecipientUniqueId, tx: DBReadTransaction) -> OWSRecipientIdentity? {
        return OWSRecipientIdentity.fetch(recipientUniqueId: recipientUniqueId, tx: tx)
    }

    public func removeRecipientIdentity(for recipientUniqueId: RecipientUniqueId, tx: DBWriteTransaction) {
        if let recipientIdentity = recipientIdentity(for: recipientUniqueId, tx: tx) {
            recipientIdentity.delete(tx: tx)
        }
    }

    // MARK: - Local Identity

    public func generateNewIdentityKeyPair() -> IdentityKeyPair {
        return .generate()
    }

    public func identityKeyPair(for identity: OWSIdentity, tx: DBReadTransaction) -> IdentityKeyPair? {
        let identityKeyPairData = ownIdentityKeyValueStore.fetchValue(Data.self, forKey: identity.persistenceKey, tx: tx)
        guard let identityKeyPairData else {
            return nil
        }
        do {
            return try IdentityKeyPair(bytes: identityKeyPairData)
        } catch {
            owsFailDebug("couldn't decode identity key: \(error)")
            return nil
        }
    }

    public func setIdentityKeyPair(_ keyPair: IdentityKeyPair?, for identity: OWSIdentity, tx: DBWriteTransaction) {
        // Under no circumstances may we *clear* our *ACI* identity key.
        owsPrecondition(keyPair != nil || identity != .aci)
        ownIdentityKeyValueStore.writeValue(keyPair?.serialize(), forKey: identity.persistenceKey, tx: tx)
    }

    // MARK: - Remote Identity Keys

    public func identityKey(for address: SignalServiceAddress, tx: DBReadTransaction) -> Data? {
        switch recipientIdFinder.recipientUniqueId(for: address, tx: tx) {
        case .none, .some(.failure(.mustNotUsePniBecauseAciExists)):
            return nil
        case .some(.success(let recipientUniqueId)):
            return _identityKey(for: recipientUniqueId, tx: tx)
        }
    }

    public func identityKey(for serviceId: ServiceId, tx: DBReadTransaction) throws -> IdentityKey? {
        guard let recipientIdResult = recipientIdFinder.recipientUniqueId(for: serviceId, tx: tx) else {
            return nil
        }
        guard let keyData = try _identityKey(for: recipientIdResult.get(), tx: tx) else { return nil }
        return try IdentityKey(publicKey: PublicKey(keyData: keyData))
    }

    private func _identityKey(for recipientUniqueId: RecipientUniqueId, tx: DBReadTransaction) -> Data? {
        owsAssertDebug(!recipientUniqueId.isEmpty)
        return OWSRecipientIdentity.fetch(recipientUniqueId: recipientUniqueId, tx: tx)?.identityKey
    }

    @discardableResult
    public func saveIdentityKey(
        _ identityKey: Data,
        for serviceId: ServiceId,
        shouldUpdateStorageService: Bool,
        tx: DBWriteTransaction,
    ) -> Result<IdentityChange, RecipientIdError> {
        let recipientResult = recipientIdFinder.ensureRecipient(for: serviceId, tx: tx)
        return recipientResult.map({
            return _saveIdentityKey(
                identityKey,
                for: serviceId,
                recipient: $0,
                shouldUpdateStorageService: shouldUpdateStorageService,
                tx: tx,
            )
        })
    }

    private func _saveIdentityKey(
        _ identityKey: Data,
        for serviceId: ServiceId,
        recipient: SignalRecipient,
        shouldUpdateStorageService: Bool,
        tx: DBWriteTransaction,
    ) -> IdentityChange {
        owsAssertDebug(identityKey.count == Constants.storedIdentityKeyLength)

        let existingIdentity = OWSRecipientIdentity.fetch(recipientUniqueId: recipient.uniqueId, tx: tx)
        guard var existingIdentity else {
            Logger.info("Saving first-use identity for \(serviceId)")
            var newIdentity = OWSRecipientIdentity(
                uniqueId: recipient.uniqueId,
                identityKey: identityKey,
                isFirstKnownKey: true,
                createdAt: Date(),
                verificationState: .default,
            )
            newIdentity.insert(tx: tx)
            // Cancel any pending verification state sync messages for this recipient.
            clearSyncMessage(for: recipient.uniqueId, tx: tx)
            fireIdentityStateChangeNotification(after: tx)
            if shouldUpdateStorageService {
                storageServiceManager.recordPendingUpdates(updatedRecipientUniqueIds: [recipient.uniqueId])
            }
            return .newOrUnchanged
        }

        guard existingIdentity.identityKey != identityKey else {
            noteReceivedIdentityKey(identityKey, for: serviceId, identity: &existingIdentity, tx: tx)
            return .newOrUnchanged
        }

        let verificationState: VerificationState
        switch VerificationState(existingIdentity.verificationState) {
        case .implicit(isAcknowledged: _):
            verificationState = .implicit(isAcknowledged: false)
        case .verified, .noLongerVerified:
            verificationState = .noLongerVerified
        }
        Logger.info("Saving new identity for \(serviceId): \(existingIdentity.verificationState) -> \(verificationState)")
        insertIdentityChangeInfoMessage(for: serviceId, wasIdentityVerified: existingIdentity.wasIdentityVerified, tx: tx)
        existingIdentity.updateWith(
            identityKey: identityKey,
            isFirstKnownKey: false,
            createdAt: Date(),
            verificationState: verificationState.rawValue,
            tx: tx,
        )
        sessionStore.archiveSessions(forRecipientId: recipient.id, localIdentity: .aci, tx: tx)
        // Cancel any pending verification state sync messages for this recipient.
        clearSyncMessage(for: recipient.uniqueId, tx: tx)
        if shouldUpdateStorageService {
            storageServiceManager.recordPendingUpdates(updatedRecipientUniqueIds: [recipient.uniqueId])
        }
        return .replacedExisting
    }

    /// Called when a message is decrypted on an archived session, which may
    /// belong to a retired identity key. Unlike `saveIdentityKey`, this never
    /// changes the stored identity key.
    func recordReceivedIdentityKey(
        _ identityKey: IdentityKey,
        for serviceId: ServiceId,
        tx: DBWriteTransaction,
    ) {
        guard
            case .success(let recipientUniqueId)? = recipientIdFinder.recipientUniqueId(for: serviceId, tx: tx),
            var identity = OWSRecipientIdentity.fetch(recipientUniqueId: recipientUniqueId, tx: tx)
        else {
            return
        }
        noteReceivedIdentityKey(identityKey.publicKey.keyBytes, for: serviceId, identity: &identity, tx: tx)
    }

    /// Inserts a safety number change if a message was received under a
    /// different identity key than the last one, such as a retired key on an
    /// archived session, or the stored key again afterwards.
    private func noteReceivedIdentityKey(
        _ identityKey: Data,
        for serviceId: ServiceId,
        identity: inout OWSRecipientIdentity,
        tx: DBWriteTransaction,
    ) {
        guard identity.lastReceivedIdentityKey != identityKey else {
            return
        }
        Logger.info("Received under a different identity key for \(serviceId)")
        identity.updateWith(lastReceivedIdentityKey: identityKey, tx: tx)
        insertIdentityChangeInfoMessage(for: serviceId, wasIdentityVerified: false, tx: tx)
    }

    public func insertIdentityChangeInfoMessage(
        for serviceId: ServiceId,
        wasIdentityVerified: Bool,
        tx: DBWriteTransaction,
    ) {
        let contactThread = TSContactThread.getOrCreateThread(
            withContactAddress: SignalServiceAddress(serviceId),
            transaction: tx,
        )
        let contactThreadMessage: TSErrorMessage = .nonblockingIdentityChange(
            thread: contactThread,
            address: SignalServiceAddress(serviceId),
            wasIdentityVerified: wasIdentityVerified,
        )
        contactThreadMessage.anyInsert(transaction: tx)

        for groupThread in TSGroupThread.activeGroupThreads(withFullMember: SignalServiceAddress(serviceId), tx: tx) {
            TSErrorMessage.nonblockingIdentityChange(
                thread: groupThread,
                address: SignalServiceAddress(serviceId),
                wasIdentityVerified: wasIdentityVerified,
            ).anyInsert(transaction: tx)
        }

        notificationPresenter.notifyUser(forErrorMessage: contactThreadMessage, thread: contactThread, transaction: tx)
        fireIdentityStateChangeNotification(after: tx)
    }

    public func insertSessionSwitchoverEvent(
        for recipient: SignalRecipient,
        phoneNumber: String?,
        tx: DBWriteTransaction,
    ) {
        guard let contactThread = TSContactThread.getWithContactAddress(recipient.address, transaction: tx) else {
            return
        }
        let sessionSwitchoverEvent: TSInfoMessage = .makeForSessionSwitchover(
            contactThread: contactThread,
            phoneNumber: phoneNumber,
        )
        sessionSwitchoverEvent.anyInsert(transaction: tx)
    }

    func mergeRecipient(
        _ recipient: SignalRecipient,
        into targetRecipient: inout SignalRecipient,
        shouldUpdateStorageService: Bool,
        tx: DBWriteTransaction,
    ) {
        let recipientPair = MergePair(fromValue: recipient, intoValue: targetRecipient)
        let recipientIdentity = recipientPair.map {
            OWSRecipientIdentity.fetch(recipientUniqueId: $0.uniqueId, tx: tx)
        }
        guard let fromValue = recipientIdentity.fromValue else {
            return
        }
        if recipientIdentity.intoValue == nil {
            var newIdentity = OWSRecipientIdentity(
                uniqueId: targetRecipient.uniqueId,
                identityKey: fromValue.identityKey,
                isFirstKnownKey: fromValue.isFirstKnownKey,
                createdAt: fromValue.createdAt,
                verificationState: fromValue.verificationState,
                lastReceivedIdentityKey: fromValue.lastReceivedIdentityKey,
            )
            newIdentity.insert(tx: tx)
        }
        fromValue.delete(tx: tx)
    }

    // MARK: - Trust

    public func untrustedIdentityForSending(
        to address: SignalServiceAddress,
        untrustedThreshold: Date?,
        tx: DBReadTransaction,
    ) -> OWSRecipientIdentity? {
        let recipientIdentity = recipientIdentity(for: address, tx: tx)
        let isTrusted = isIdentityKeyTrustedForSending(
            address: address,
            recipientIdentity: recipientIdentity,
            untrustedThreshold: untrustedThreshold,
            tx: tx,
        )
        return isTrusted ? nil : recipientIdentity
    }

    private func isIdentityKeyTrustedForSending(
        address: SignalServiceAddress,
        recipientIdentity: OWSRecipientIdentity?,
        untrustedThreshold: Date?,
        tx: DBReadTransaction,
    ) -> Bool {
        owsAssertDebug(address.isValid)

        if address.isLocalAddress {
            guard let recipientIdentity else {
                // Trust on first use.
                return true
            }
            return isTrustedLocalKey(recipientIdentity.identityKey, tx: tx)
        }

        return canSend(to: recipientIdentity, untrustedThreshold: untrustedThreshold)
    }

    func isTrustedIdentityKey(
        _ identityKey: IdentityKey,
        serviceId: ServiceId,
        direction: TSMessageDirection,
        tx: DBReadTransaction,
    ) throws -> Bool {
        let localIdentifiers = tsAccountManager.localIdentifiers(tx: tx)
        if localIdentifiers?.aci == serviceId {
            return isTrustedLocalKey(identityKey.publicKey.keyBytes, tx: tx)
        }

        switch direction {
        case .incoming:
            return true
        case .outgoing:
            guard let recipientUniqueId = try recipientIdFinder.recipientUniqueId(for: serviceId, tx: tx)?.get() else {
                owsFailDebug("Couldn't find recipientUniqueId for outgoing message.")
                return false
            }
            let recipientIdentity = OWSRecipientIdentity.fetch(
                recipientUniqueId: recipientUniqueId,
                tx: tx,
            )
            if let recipientIdentity, recipientIdentity.identityKey != identityKey.publicKey.keyBytes {
                Logger.warn("Key mismatch for \(serviceId)")
                throw IdentityManagerError.identityKeyMismatchForOutgoingMessage
            }
            return canSend(to: recipientIdentity, untrustedThreshold: nil)
        }
    }

    private func isTrustedLocalKey(_ identityKey: Data, tx: DBReadTransaction) -> Bool {
        let localIdentityKeyPair = identityKeyPair(for: .aci, tx: tx)
        guard localIdentityKeyPair?.publicKey.keyBytes == identityKey else {
            owsFailDebug("Wrong identity key for local account.")
            return false
        }
        return true
    }

    private func canSend(to recipientIdentity: OWSRecipientIdentity?, untrustedThreshold: Date?) -> Bool {
        guard let recipientIdentity else {
            // Trust on first use.
            return true
        }

        if recipientIdentity.isFirstKnownKey {
            return true
        }

        switch recipientIdentity.verificationState {
        case .default:
            // This user has never been explicitly verified, but we still want to check
            // if the identity key is one we newly learned about to give the local user
            // time to ensure they wish to send. If it has been created in the last N
            // seconds, we'll treat it as untrusted so sends fail. This is a best
            // effort, and we'll continue to allow sending to the user after the "new"
            // window elapses without any explicit action from the local user.
            let untrustedThreshold = untrustedThreshold ?? Date(timeIntervalSinceNow: -Constants.defaultUntrustedInterval)
            guard recipientIdentity.createdAt <= untrustedThreshold else {
                Logger.warn("Not trusting new identity for \(recipientIdentity.uniqueId)")
                return false
            }
            return true
        case .defaultAcknowledged:
            return true
        case .verified:
            return true
        case .noLongerVerified:
            // This user was previously verified and their key has changed. We will not trust
            // them again until the user explicitly acknowledges the key change.
            Logger.warn("Not trusting no-longer-verified identity for \(recipientIdentity.uniqueId)")
            return false
        }
    }

    // MARK: - Sync Messages

    private func enqueueSyncMessage(for recipientUniqueId: RecipientUniqueId, tx: DBWriteTransaction) {
        queuedVerificationStateSyncMessagesKeyValueStore.writeValue(true, forKey: recipientUniqueId, tx: tx)
        DispatchQueue.main.async { self.tryToSyncQueuedVerificationStates() }
    }

    private func clearSyncMessage(for key: String, tx: DBWriteTransaction) {
        queuedVerificationStateSyncMessagesKeyValueStore.removeValue(forKey: key, tx: tx)
    }

    public func tryToSyncQueuedVerificationStates() {
        AssertIsOnMainThread()
        appReadiness.runNowOrWhenMainAppDidBecomeReadyAsync {
            DispatchQueue.global().async { self.syncQueuedVerificationStates() }
        }
    }

    private func syncQueuedVerificationStates() {
        guard let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction() else {
            return
        }
        let thread = TSContactThread.getOrCreateThread(contactAddress: registeredState.localIdentifiers.aciAddress)
        let allKeys = db.read { tx in queuedVerificationStateSyncMessagesKeyValueStore.fetchKeys(tx: tx) }
        // We expect very few keys in practice, and each key triggers multiple
        // database write transactions. If we do end up with thousands of keys,
        // using a separate transaction avoids long blocks.
        for key in allKeys {
            let syncMessage = db.write { tx -> OutgoingVerificationStateSyncMessage? in
                guard let syncMessage = buildVerificationStateSyncMessage(for: key, localThread: thread, tx: tx) else {
                    queuedVerificationStateSyncMessagesKeyValueStore.removeValue(forKey: key, tx: tx)
                    return nil
                }
                return syncMessage
            }
            guard let syncMessage else {
                continue
            }
            sendVerificationStateSyncMessage(for: key, message: syncMessage)
        }
    }

    private func buildVerificationStateSyncMessage(
        for key: String,
        localThread: TSContactThread,
        tx: DBReadTransaction,
    ) -> OutgoingVerificationStateSyncMessage? {
        let shouldSendSyncMessage = queuedVerificationStateSyncMessagesKeyValueStore.fetchValue(Bool.self, forKey: key, tx: tx)
        guard shouldSendSyncMessage == true else {
            return nil
        }

        let recipientUniqueId = key.nilIfEmpty
        guard let recipientUniqueId else {
            return nil
        }

        let recipientIdentity = OWSRecipientIdentity.fetch(recipientUniqueId: recipientUniqueId, tx: tx)

        guard let recipientIdentity else {
            owsFailDebug("Couldn't load recipient identity for \(recipientUniqueId)")
            return nil
        }

        guard let identityKey = try? recipientIdentity.identityKeyObject else {
            owsFailDebug("Invalid recipient identity key for \(recipientUniqueId)")
            return nil
        }

        // We don't want to sync "no longer verified" state. Other
        // clients can figure this out from the /profile/ endpoint, and
        // this can cause data loss as a user's devices overwrite each
        // other's verification.
        if recipientIdentity.verificationState == .noLongerVerified {
            owsFailDebug("Queue verification state is invalid for \(recipientUniqueId)")
            return nil
        }

        guard let recipient = recipientStore.fetchRecipient(uniqueId: recipientUniqueId, tx: tx) else {
            return nil
        }

        return OutgoingVerificationStateSyncMessage(
            localThread: localThread,
            verificationState: recipientIdentity.verificationState,
            identityKey: identityKey.serialize(),
            verificationForRecipientAddress: recipient.address,
            tx: tx,
        )
    }

    private func sendVerificationStateSyncMessage(for recipientUniqueId: RecipientUniqueId, message: OutgoingVerificationStateSyncMessage) {
        let syncMessagePromise = self.db.write { tx in
            let preparedMessage = PreparedOutgoingMessage.preprepared(
                transientMessageWithoutAttachments: message,
            )
            return self.messageSenderJobQueue.add(
                .promise,
                message: preparedMessage,
                limitToCurrentProcessLifetime: true,
                transaction: tx,
            )
        }
        syncMessagePromise.done(on: DispatchQueue.global()) {
            Logger.info("Successfully sent verification state sync message")
            self.db.write { tx in self.clearSyncMessage(for: recipientUniqueId, tx: tx) }
        }.catch(on: DispatchQueue.global()) { error in
            Logger.error("Failed to send verification state sync message: \(error)")
        }
    }

    // MARK: - Verification

    public func verificationState(for address: SignalServiceAddress, tx: DBReadTransaction) -> VerificationState {
        return VerificationState(recipientIdentity(for: address, tx: tx)?.verificationState ?? .default)
    }

    public func setVerificationState(
        _ verificationState: VerificationState,
        of identityKey: Data,
        for address: SignalServiceAddress,
        isUserInitiatedChange: Bool,
        tx: DBWriteTransaction,
    ) -> ChangeVerificationStateResult {
        owsAssertDebug(identityKey.count == Constants.storedIdentityKeyLength)

        guard var recipient = recipientStore.fetchRecipient(address: address, tx: tx) else {
            owsFailDebug("Missing SignalRecipient")
            return .error
        }
        let recipientUniqueId = recipient.uniqueId
        let recipientIdentity = OWSRecipientIdentity.fetch(recipientUniqueId: recipientUniqueId, tx: tx)
        guard var recipientIdentity else {
            owsFailDebug("Missing OWSRecipientIdentity.")
            return .error
        }

        guard recipientIdentity.identityKey == identityKey else {
            Logger.warn("Can't change verification state for outdated identity key")
            return .error
        }

        let oldVerificationState = VerificationState(recipientIdentity.verificationState)
        if oldVerificationState == verificationState {
            return .redundant
        }

        // If we're sending to a Pni, the identity key might change. If that
        // happens, we can acknowledge it, but we can't mark it as verified.
        if recipient.pni != nil, recipient.aciString == nil {
            switch verificationState {
            case .verified, .noLongerVerified, .implicit(isAcknowledged: false):
                owsFailDebug("Can't mark Pni recipient as verified/no longer verified.")
                return .error
            case .implicit(isAcknowledged: true):
                break
            }
        }

        Logger.info("setVerificationState for \(recipientUniqueId): \(recipientIdentity.verificationState) -> \(verificationState)")
        recipientIdentity.updateWith(
            verificationState: verificationState.rawValue,
            tx: tx,
        )

        switch (oldVerificationState, verificationState) {
        case (.implicit, .implicit):
            // We're only changing `isAcknowledged`, and that doesn't impact Storage
            // Service, sync messages, or chat events.
            break
        default:
            if isUserInitiatedChange {
                switch verificationState {
                case .verified:
                    // If you mark someone as verified on this device, add them
                    // to the profile whitelist so they become a "Signal
                    // Connection". (Other devices will learn about this via
                    // Storage Service like normal.)
                    profileManager.addRecipientToProfileWhitelist(&recipient, userProfileWriter: .localUser, tx: tx)
                case .noLongerVerified, .implicit:
                    break
                }

                saveChangeMessages(for: recipient, verificationState: verificationState, isLocalChange: true, tx: tx)
                enqueueSyncMessage(for: recipientUniqueId, tx: tx)

                // Verification state has changed, so notify storage service.
                storageServiceManager.recordPendingUpdates(updatedRecipientUniqueIds: [recipientUniqueId])
            } else {
                // Cancel any pending verification state sync messages for this recipient.
                clearSyncMessage(for: recipientUniqueId, tx: tx)
            }
        }
        fireIdentityStateChangeNotification(after: tx)
        return .success
    }

    // MARK: - Verified

    public func processIncomingVerifiedProto(_ verified: SSKProtoVerified, tx: DBWriteTransaction) throws {
        guard let aci = try? verified.destinationAciBinary.map({ try Aci.parseFrom(serviceIdBinary: $0) }) else {
            return owsFailDebug("Verification state sync message missing destination.")
        }
        Logger.info("Received verification state message for \(aci)")
        guard let rawIdentityKey = verified.identityKey else {
            return owsFailDebug("Verification state sync message for \(aci) with malformed identityKey")
        }
        let identityKey = try IdentityKey(bytes: rawIdentityKey)

        switch verified.state {
        case .default:
            applyVerificationStateAction(
                .clearVerification,
                aci: aci,
                identityKey: identityKey,
                overwriteOnConflict: false,
                tx: tx,
            )
        case .verified:
            applyVerificationStateAction(
                .markVerified,
                aci: aci,
                identityKey: identityKey,
                overwriteOnConflict: true,
                tx: tx,
            )
        case .unverified:
            return owsFailDebug("Verification state sync message for \(aci) has unverified state")
        case .none:
            return owsFailDebug("Verification state sync message for \(aci) has no state")
        }
    }

    private enum VerificationStateAction {
        case markVerified
        case clearVerification
    }

    private func applyVerificationStateAction(
        _ verificationStateAction: VerificationStateAction,
        aci: Aci,
        identityKey: IdentityKey,
        overwriteOnConflict: Bool,
        tx: DBWriteTransaction,
    ) {
        let recipient = recipientFetcher.fetchOrCreate(serviceId: aci, tx: tx)
        let recipientUniqueId = recipient.uniqueId
        var recipientIdentity = OWSRecipientIdentity.fetch(recipientUniqueId: recipientUniqueId, tx: tx)

        let shouldSaveIdentityKey: Bool
        let shouldInsertChangeMessages: Bool

        if let recipientIdentity {
            let didChangeIdentityKey = recipientIdentity.identityKey != identityKey.publicKey.keyBytes
            if didChangeIdentityKey, !overwriteOnConflict {
                // The conflict case where we receive a verification sync message whose
                // identity key disagrees with the local identity key for this recipient.
                Logger.warn("Non-matching identityKey for \(aci)")
                return
            }
            shouldSaveIdentityKey = didChangeIdentityKey
            shouldInsertChangeMessages = true
        } else if verificationStateAction == .clearVerification {
            // There's no point in creating a new recipient identity just to set its
            // verification state to default.
            return
        } else {
            shouldSaveIdentityKey = true
            shouldInsertChangeMessages = false
        }

        if shouldSaveIdentityKey {
            // Ensure a remote identity exists for this key. We may be learning about
            // it for the first time.
            saveIdentityKey(identityKey, for: aci, shouldUpdateStorageService: false, tx: tx)
            recipientIdentity = OWSRecipientIdentity.fetch(recipientUniqueId: recipientUniqueId, tx: tx)
        }

        guard var recipientIdentity else {
            return owsFailDebug("Missing expected identity for \(aci)")
        }
        guard recipientIdentity.identityKey == identityKey.publicKey.keyBytes else {
            return owsFailDebug("Unexpected identityKey for \(aci)")
        }

        let oldVerificationState: VerificationState = VerificationState(recipientIdentity.verificationState)
        let newVerificationState: VerificationState

        switch verificationStateAction {
        case .markVerified:
            switch oldVerificationState {
            case .verified:
                return
            case .noLongerVerified, .implicit(isAcknowledged: _):
                newVerificationState = .verified
            }
        case .clearVerification:
            switch oldVerificationState {
            case .implicit:
                return // We can keep any implicit state.
            case .verified, .noLongerVerified:
                newVerificationState = .implicit(isAcknowledged: false)
            }
        }

        Logger.info("for \(aci): \(oldVerificationState) -> \(newVerificationState)")
        recipientIdentity.updateWith(
            verificationState: newVerificationState.rawValue,
            tx: tx,
        )

        if shouldInsertChangeMessages {
            saveChangeMessages(for: recipient, verificationState: newVerificationState, isLocalChange: false, tx: tx)
        }
    }

    private func saveChangeMessages(
        for signalRecipient: SignalRecipient,
        verificationState: VerificationState,
        isLocalChange: Bool,
        tx: DBWriteTransaction,
    ) {
        let address = signalRecipient.address

        var relevantThreads = [TSThread]()
        relevantThreads.append(TSContactThread.getOrCreateThread(withContactAddress: address, transaction: tx))
        relevantThreads.append(contentsOf: TSGroupThread.groupThreads(withFullMember: address, tx: tx))

        for thread in relevantThreads {
            OWSVerificationStateChangeMessage(
                thread: thread,
                timestamp: MessageTimestampGenerator.sharedInstance.generateTimestamp(),
                recipientAddress: address,
                verificationState: verificationState.rawValue,
                isLocalChange: isLocalChange,
            ).anyInsert(transaction: tx)
        }
    }

    // MARK: - Phone Number Sharing

    public func shouldSharePhoneNumber(with recipient: ServiceId, tx: DBReadTransaction) -> Bool {
        guard let recipient = recipient as? Aci else {
            return false
        }
        let aciString = recipient.serviceIdUppercaseString
        return shareMyPhoneNumberStore.fetchValue(Bool.self, forKey: aciString, tx: tx) ?? false
    }

    public func setShouldSharePhoneNumber(with recipient: Aci, tx: DBWriteTransaction) {
        let aciString = recipient.serviceIdUppercaseString
        shareMyPhoneNumberStore.writeValue(true, forKey: aciString, tx: tx)
    }

    public func clearShouldSharePhoneNumber(with recipient: Aci, tx: DBWriteTransaction) {
        let aciString = recipient.serviceIdUppercaseString
        shareMyPhoneNumberStore.removeValue(forKey: aciString, tx: tx)
    }

    public func clearShouldSharePhoneNumberForEveryone(tx: DBWriteTransaction) {
        shareMyPhoneNumberStore.removeAll(tx: tx)
    }

    // MARK: - Batch Identity Lookup

    public func batchUpdateIdentityKeys(for serviceIds: [ServiceId]) async throws {
        let serviceIds = Array(Set(serviceIds))
        var remainingServiceIds = serviceIds[...]

        while !remainingServiceIds.isEmpty {
            let batchServiceIds = remainingServiceIds.prefix(OWSRequestFactory.batchIdentityCheckElementsLimit)
            remainingServiceIds = remainingServiceIds.dropFirst(OWSRequestFactory.batchIdentityCheckElementsLimit)

            Logger.info("Performing batch identity key lookup for \(batchServiceIds.count) recipients. \(remainingServiceIds.count) remaining.")

            let elements = self.db.read { tx in
                batchServiceIds.compactMap { serviceId -> [String: String]? in
                    guard let identityKey = try? self.identityKey(for: serviceId, tx: tx) else { return nil }

                    let externalIdentityKey = identityKey.serialize()
                    let identityKeyDigest = Data(SHA256.hash(data: externalIdentityKey))

                    return ["uuid": serviceId.serviceIdString, "fingerprint": Data(identityKeyDigest.prefix(4)).base64EncodedString()]
                }
            }

            let request = OWSRequestFactory.batchIdentityCheckRequest(elements: elements)

            let response = try await self.networkManager.asyncRequest(request)

            guard response.responseStatusCode == 200 else {
                throw response.asError()
            }

            guard let responseDictionary = response.responseBodyDict else {
                throw OWSAssertionError("Missing or invalid JSON")
            }

            guard let responseElements = responseDictionary["elements"] as? [[String: String]], !responseElements.isEmpty else {
                continue // No safety number changes
            }

            Logger.info("Detected \(responseElements.count) identity key changes via batch request")

            await self.db.awaitableWrite { tx in
                for element in responseElements {
                    guard
                        let serviceIdString = element["uuid"],
                        let serviceId = try? ServiceId.parseFrom(serviceIdString: serviceIdString)
                    else {
                        owsFailDebug("Invalid uuid in batch identity response")
                        continue
                    }

                    guard
                        let encodedIdentityKey = element["identityKey"],
                        let externalIdentityKey = Data(base64Encoded: encodedIdentityKey),
                        let identityKey = try? IdentityKey(bytes: externalIdentityKey)
                    else {
                        owsFailDebug("Missing or invalid identity key in batch identity response")
                        continue
                    }

                    self.saveIdentityKey(identityKey, for: serviceId, shouldUpdateStorageService: true, tx: tx)
                }
            }
        }
    }
}

// MARK: - ObjC Bridge

class OWSIdentityManagerObjCBridge: NSObject {
    @objc
    static func identityKey(forAddress address: SignalServiceAddress) -> Data? {
        return SSKEnvironment.shared.databaseStorageRef.read { tx in
            let identityManager = DependenciesBridge.shared.identityManager
            return identityManager.identityKey(for: address, tx: tx)
        }
    }
}

// MARK: - Unit Tests

#if TESTABLE_BUILD

extension OWSIdentityManager {
    @discardableResult
    func generateAndPersistNewIdentityKey(for identity: OWSIdentity) -> IdentityKeyPair {
        let result = generateNewIdentityKeyPair()
        DependenciesBridge.shared.db.write { tx in
            setIdentityKeyPair(result, for: identity, tx: tx)
        }
        return result
    }
}

#endif
