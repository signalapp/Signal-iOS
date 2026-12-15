//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

public protocol MessageSender {
    func sendMessage(
        _ preparedOutgoingMessage: PreparedOutgoingMessage,
    ) async -> SendMessageResult
}

protocol DeviceMessageBuilder {
    func buildDeviceMessages(
        serviceId: ServiceId,
        encryptionStyle: EncryptionStyle,
        buildPlaintextContent: (DeviceId, DBWriteTransaction) throws -> Data,
        isTransient: Bool,
        sealedSenderParameters: SealedSenderParameters?,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async throws -> [DeviceMessage]
}

public class MessageSenderImpl: MessageSender, DeviceMessageBuilder {

    private var preKeyManager: PreKeyManager { DependenciesBridge.shared.preKeyManager }

    let accountChecker: AccountChecker
    private let groupSendEndorsementStore: GroupSendEndorsementStore
    let senderKeySendingManager: SenderKeySendingManager

    init(
        accountChecker: AccountChecker,
        groupSendEndorsementStore: GroupSendEndorsementStore,
        senderKeySendingManager: SenderKeySendingManager,
    ) {
        self.accountChecker = accountChecker
        self.groupSendEndorsementStore = groupSendEndorsementStore
        self.senderKeySendingManager = senderKeySendingManager

    }

    // MARK: - Creating Signal Protocol Sessions

    private func validSession(for serviceId: ServiceId, deviceId: DeviceId, tx: DBReadTransaction) throws -> LibSignalClient.SessionRecord? {
        let sessionStore = DependenciesBridge.shared.signalProtocolStoreManager.signalProtocolStore(for: .aci).sessionStore
        do {
            guard let session = try sessionStore.loadSession(forServiceId: serviceId, deviceId: deviceId, tx: tx) else {
                return nil
            }
            guard session.hasCurrentState else {
                return nil
            }
            return session
        } catch {
            switch error {
            case RecipientIdError.mustNotUsePniBecauseAciExists:
                throw error
            default:
                return nil
            }
        }
    }

    /// Establishes a session with the recipient if one doesn't already exist.
    private func createSession(
        forServiceId serviceId: ServiceId,
        deviceId: PreKeyDevice,
        localServiceId: ServiceId,
        localDeviceId: DeviceId,
        sealedSenderParameters: SealedSenderParameters?,
    ) async throws {
        var preKeyBundle = try await makePreKeyRequest(
            serviceId: serviceId,
            deviceId: deviceId,
            sealedSenderParameters: sealedSenderParameters,
        )

        try await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { tx in
            switch deviceId {
            case .all:
                self.updateDevices(
                    serviceId: serviceId,
                    deviceIds: preKeyBundle.devices.map(\.deviceId),
                    tx: tx,
                )
            case .specific(let deviceId):
                owsAssertDebug(preKeyBundle.devices.map(\.deviceId) == [deviceId], "Server returned unexpected device bundles.")
                preKeyBundle.devices.removeAll(where: { $0.deviceId != deviceId })
                guard preKeyBundle.devices.map(\.deviceId) == [deviceId] else {
                    throw OWSAssertionError("The server didn't return a bundle for the device we requested.")
                }
            }
            try self._createSessions(
                for: preKeyBundle,
                serviceId: serviceId,
                localServiceId: localServiceId,
                localDeviceId: localDeviceId,
                tx: tx,
            )
        }
    }

    private enum PreKeyDevice {
        case all
        case specific(DeviceId)
    }

    private func makePreKeyRequest(
        serviceId: ServiceId,
        deviceId: PreKeyDevice,
        sealedSenderParameters: SealedSenderParameters?,
    ) async throws -> SignalServiceKit.PreKeyBundle {
        // As an optimization, skip the request if an error is guaranteed.
        if willDefinitelyHaveUntrustedIdentityError(for: serviceId) {
            Logger.warn("Skipping prekey request due to untrusted identity.")
            throw UntrustedIdentityError(serviceId: serviceId)
        }

        if willLikelyHaveInvalidKeySignatureError(for: serviceId) {
            Logger.warn("Skipping prekey request due to invalid prekey signature.")

            // Check if this error is happening repeatedly. If so, return an
            // InvalidKeySignatureError as a terminal failure.
            throw InvalidKeySignatureError(serviceId: serviceId, isTerminalFailure: true)
        }

        var requestOptions: RequestMaker.Options = []

        // If we're sending a story, we can use the identified connection to fetch
        // pre keys and the unidentified connection to send the message. For other
        // types of messages, we expect unidentified message sends to fail if we
        // can't fetch pre keys via the unidentified connection.
        if let sealedSenderParameters, sealedSenderParameters.message.isStorySend {
            requestOptions.insert(.allowIdentifiedFallback)
        }

        let requestMaker = RequestMaker(
            label: "Prekey Fetch",
            serviceId: serviceId,
            canUseStoryAuth: false,
            accessKey: sealedSenderParameters?.unidentifiedAccess?.value,
            endorsement: sealedSenderParameters?.endorsement,
            authedAccount: .implicit,
            options: requestOptions,
        )

        let deviceIdParam: String
        switch deviceId {
        case .all:
            deviceIdParam = "*"
        case .specific(let deviceId):
            deviceIdParam = String(deviceId.rawValue)
        }
        let result = try await requestMaker.makeRequest {
            return OWSRequestFactory.recipientPreKeyRequest(serviceId: serviceId, deviceId: deviceIdParam, auth: $0)
        }
        guard let responseData = result.response.responseBodyData else {
            throw OWSAssertionError("Prekey fetch missing response object.")
        }
        guard let bundle = try? JSONDecoder().decode(SignalServiceKit.PreKeyBundle.self, from: responseData) else {
            throw OWSAssertionError("Prekey fetch returned an invalid bundle.")
        }
        return bundle
    }

    private func _createSessions(
        for preKeyBundle: SignalServiceKit.PreKeyBundle,
        serviceId: ServiceId,
        localServiceId: ServiceId,
        localDeviceId: DeviceId,
        tx: DBWriteTransaction,
    ) throws {
        assert(!Thread.isMainThread)

        for deviceBundle in preKeyBundle.devices {
            try _createSession(
                for: deviceBundle,
                serviceId: serviceId,
                identityKey: preKeyBundle.identityKey,
                localServiceId: localServiceId,
                localDeviceId: localDeviceId,
                tx: tx,
            )
        }
    }

    private func _createSession(
        for deviceBundle: SignalServiceKit.PreKeyBundle.PreKeyDeviceBundle,
        serviceId: ServiceId,
        identityKey: IdentityKey,
        localServiceId: ServiceId,
        localDeviceId: DeviceId,
        tx transaction: DBWriteTransaction,
    ) throws {
        let deviceId = deviceBundle.deviceId

        if try validSession(for: serviceId, deviceId: deviceId, tx: transaction) != nil {
            Logger.warn("Session already exists for \(serviceId), deviceId: \(deviceId).")
            return
        }

        Logger.info("Creating session for \(serviceId), deviceId: \(deviceId); signed \(deviceBundle.signedPreKey.keyId), one-time \(deviceBundle.preKey?.keyId as Optional), kyber \(deviceBundle.pqPreKey.keyId as Optional)")

        let bundle: LibSignalClient.PreKeyBundle
        if let preKey = deviceBundle.preKey {
            bundle = try LibSignalClient.PreKeyBundle(
                registrationId: deviceBundle.registrationId,
                deviceId: deviceId.uint32Value,
                prekeyId: preKey.keyId,
                prekey: preKey.publicKey,
                signedPrekeyId: deviceBundle.signedPreKey.keyId,
                signedPrekey: deviceBundle.signedPreKey.publicKey,
                signedPrekeySignature: deviceBundle.signedPreKey.signature,
                identity: identityKey,
                kyberPrekeyId: deviceBundle.pqPreKey.keyId,
                kyberPrekey: deviceBundle.pqPreKey.publicKey,
                kyberPrekeySignature: deviceBundle.pqPreKey.signature,
            )
        } else {
            bundle = try LibSignalClient.PreKeyBundle(
                registrationId: deviceBundle.registrationId,
                deviceId: deviceId.uint32Value,
                signedPrekeyId: deviceBundle.signedPreKey.keyId,
                signedPrekey: deviceBundle.signedPreKey.publicKey,
                signedPrekeySignature: deviceBundle.signedPreKey.signature,
                identity: identityKey,
                kyberPrekeyId: deviceBundle.pqPreKey.keyId,
                kyberPrekey: deviceBundle.pqPreKey.publicKey,
                kyberPrekeySignature: deviceBundle.pqPreKey.signature,
            )
        }

        do {
            let identityManager = DependenciesBridge.shared.identityManager
            let protocolAddress = ProtocolAddress(serviceId, deviceId: deviceId.uint32Value)
            try processPreKeyBundle(
                bundle,
                for: protocolAddress,
                ourAddress: ProtocolAddress(localServiceId, deviceId: localDeviceId),
                sessionStore: DependenciesBridge.shared.signalProtocolStoreManager.signalProtocolStore(for: .aci).sessionStore,
                identityStore: identityManager.libSignalStore(for: .aci, tx: transaction),
                context: transaction,
            )
        } catch SignalError.untrustedIdentity(_), IdentityManagerError.identityKeyMismatchForOutgoingMessage {
            Logger.warn("Found untrusted identity for \(serviceId)")
            handleUntrustedIdentityKeyError(
                serviceId: serviceId,
                identityKey: identityKey,
                transaction: transaction,
            )
            throw UntrustedIdentityError(serviceId: serviceId)
        } catch SignalError.invalidSignature(_) {
            Logger.error("Invalid key signature for \(serviceId)")

            // Received this error from the server, so this could either be
            // an invalid key due to a broken client, or it may be a random
            // corruption in transit.  Mark having encountered an error for
            // this recipient so later checks can determine if this has happend
            // more than once and fail early.
            // The error thrown here is considered non-terminal which allows
            // the request to be retried.
            hadInvalidKeySignatureError(for: serviceId)
            throw InvalidKeySignatureError(serviceId: serviceId, isTerminalFailure: false)
        }
        owsAssertDebug(try validSession(for: serviceId, deviceId: deviceId, tx: transaction) != nil, "Couldn't create session.")
    }

    // MARK: - Untrusted Identities

    private func handleUntrustedIdentityKeyError(
        serviceId: ServiceId,
        identityKey: IdentityKey,
        transaction tx: DBWriteTransaction,
    ) {
        let identityManager = DependenciesBridge.shared.identityManager
        identityManager.saveIdentityKey(identityKey, for: serviceId, shouldUpdateStorageService: true, tx: tx)
    }

    /// If true, we expect fetching a bundle will fail no matter what it contains.
    ///
    /// If we're noLongerVerified, nothing we fetch can alter the state. The
    /// user must manually accept the new identity key and then retry the
    /// message.
    ///
    /// If we're implicit & it's not trusted, it means it changed recently. It
    /// would work if we waited a few seconds, but we want to surface the error
    /// to the user.
    ///
    /// Even though it's only a few seconds, we must not talk to the server in
    /// the implicit case because there could be many messages queued up that
    /// would all try to fetch their own bundle.
    private func willDefinitelyHaveUntrustedIdentityError(for serviceId: ServiceId) -> Bool {
        assert(!Thread.isMainThread)

        // Prekey rate limits are strict. Therefore, we want to avoid requesting
        // prekey bundles that can't be processed. After a prekey request, we might
        // not be able to process it if the new identity key isn't trusted.

        let identityManager = DependenciesBridge.shared.identityManager
        return SSKEnvironment.shared.databaseStorageRef.read { tx in
            return identityManager.untrustedIdentityForSending(
                to: SignalServiceAddress(serviceId),
                untrustedThreshold: nil,
                tx: tx,
            ) != nil
        }
    }

    // MARK: - Invalid Signatures

    private typealias InvalidSignatureCache = [ServiceId: InvalidSignatureCacheItem]
    private struct InvalidSignatureCacheItem {
        let lastErrorDate: Date
        let errorCount: UInt32
    }

    private let invalidKeySignatureCache = AtomicValue(InvalidSignatureCache(), lock: .init())

    private func hadInvalidKeySignatureError(for serviceId: ServiceId) {
        invalidKeySignatureCache.update { cache in
            var errorCount: UInt32 = 1
            if let mostRecentError = cache[serviceId] {
                errorCount = mostRecentError.errorCount + 1
            }

            cache[serviceId] = InvalidSignatureCacheItem(
                lastErrorDate: Date(),
                errorCount: errorCount,
            )
        }
    }

    private func willLikelyHaveInvalidKeySignatureError(for serviceId: ServiceId) -> Bool {
        assert(!Thread.isMainThread)

        // Similar to untrusted identity errors, when an invalid signature for a prekey
        // is encountered, it will probably be encountered for a while until the
        // target client rotates prekeys and hopfully fixes the bad signature.
        // To avoid running into prekey rate limits, remember when an error is
        // encountered and slow down sending prekey requests for this recipient.
        //
        // Additionally, there is always a chance of corruption of the prekey
        // bundle during data transmission, which would result in an invalid
        // signature of an otherwise correct bundle. To handle this rare case,
        // don't begin limiting the prekey request until after encounting the
        // second bad signature for a particular recipient.

        guard let mostRecentError = invalidKeySignatureCache.get()[serviceId] else {
            return false
        }

        let staleIdentityLifetime: TimeInterval = .minute * 5
        guard abs(mostRecentError.lastErrorDate.timeIntervalSinceNow) < staleIdentityLifetime else {

            // Error has expired, remove it to reset the count
            invalidKeySignatureCache.update { cache in
                _ = cache.removeValue(forKey: serviceId)
            }

            return false
        }

        // Let the first error go, only skip starting on the second error
        guard mostRecentError.errorCount > 1 else {
            return false
        }

        return true
    }

    // MARK: - Constructing Message Sends

    public func sendMessage(_ preparedOutgoingMessage: PreparedOutgoingMessage) async -> SendMessageResult {
        let sendFailure: SendMessageFailure?
        do {
            Logger.info("Sending \(preparedOutgoingMessage)")
            sendFailure = try await _sendMessage(preparedOutgoingMessage)
        } catch {
            Logger.warn("Couldn't send \(preparedOutgoingMessage); the overall failure is: \(error)")
            return .overallFailure(error)
        }
        if let sendFailure {
            Logger.warn("Couldn't send \(preparedOutgoingMessage); up to 3 per-recipient failures: \(sendFailure.recipientErrors.prefix(3))")
            return .recipientsFailure(sendFailure)
        }
        return .success
    }

    private func _sendMessage(_ preparedOutgoingMessage: PreparedOutgoingMessage) async throws -> SendMessageFailure? {
        await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { tx in
            preparedOutgoingMessage.updateAllUnsentRecipientsAsSending(tx: tx)
        }

        try await withThrowingTaskGroup(of: Void.self) { taskGroup in
            let uploadOperations = SSKEnvironment.shared.databaseStorageRef.read { tx in
                preparedOutgoingMessage.attachmentUploadOperations(tx: tx)
            }
            for uploadOperation in uploadOperations {
                taskGroup.addTask {
                    try await Upload.uploadQueue.runWithThrowingTask(uploadOperation)
                }
            }
            try await taskGroup.waitForAll()
        }

        return try await preparedOutgoingMessage.send(self.sendPreparedMessage(_:))
    }

    private func waitForPreKeyRotationIfNeeded(registeredState: RegisteredState) async throws {
        while let taskToWaitFor = preKeyRotationTaskIfNeeded(registeredState: registeredState) {
            try await taskToWaitFor.value
        }
    }

    private let pendingPreKeyRotation = AtomicValue<Task<Void, Error>?>(nil, lock: .init())

    private func preKeyRotationTaskIfNeeded(registeredState: RegisteredState) -> Task<Void, Error>? {
        return pendingPreKeyRotation.map { existingTask in
            if let existingTask {
                return existingTask
            }
            let databaseStorage = SSKEnvironment.shared.databaseStorageRef
            let shouldRunPreKeyRotation = databaseStorage.read { tx in
                preKeyManager.isAppLockedDueToPreKeyUpdateFailures(registeredState: registeredState, tx: tx)
            }
            if shouldRunPreKeyRotation {
                Logger.info("Rotating signed pre-key before sending message.")
                // Retry prekey update every time user tries to send a message while app is
                // disabled due to prekey update failures.
                //
                // Only try to update the signed prekey; updating it is sufficient to
                // re-enable message sending.
                return Task {
                    defer {
                        // If this succeeds, or if we hit an error, allow another attempt.
                        self.pendingPreKeyRotation.set(nil)
                    }
                    try await self.preKeyManager.rotateSignedPreKeysIfNeeded()
                }
            }
            return nil
        }
    }

    // Mark skipped recipients as such. We may skip because:
    //
    // * A recipient is no longer in the group.
    // * A recipient is blocked.
    // * A recipient is unregistered.
    // * A recipient does not have the required capability.
    private func markSkippedRecipients(
        of message: any SendableMessage,
        sendingRecipients: [ServiceId],
        tx: DBWriteTransaction,
    ) {
        let skippedRecipients = Set(message.sendingRecipientAddresses())
            .subtracting(sendingRecipients.lazy.map { SignalServiceAddress($0) })
        message.updateWithSkippedRecipients(skippedRecipients, tx: tx)
    }

    private func unsentRecipients(
        of message: any SendableMessage,
        in thread: TSThread,
        localIdentifiers: LocalIdentifiers,
        tx: DBReadTransaction,
    ) throws -> [SignalServiceAddress] {
        if message is OutgoingSyncMessage {
            return [localIdentifiers.aciAddress]
        }

        if let groupThread = thread as? TSGroupThread {
            // Send to the intersection of:
            //
            // * "sending" recipients of the message.
            // * members of the group.
            //
            // I.e. try to send a message IFF:
            //
            // * The recipient was in the group when the message was first tried to be sent.
            // * The recipient is still in the group.
            // * The recipient is in the "sending" state.

            var recipientAddresses = Set<SignalServiceAddress>()

            recipientAddresses.formUnion(message.sendingRecipientAddresses())

            // Only send to members in the latest known group member list.
            // If a member has left the group since this message was enqueued,
            // they should not receive the message.
            let groupMembership = groupThread.groupModel.groupMembership
            var currentValidRecipients = groupMembership.fullMembers

            // ...or latest known list of "additional recipients".
            if GroupManager.shouldMessageHaveAdditionalRecipients(message, groupThread: groupThread) {
                currentValidRecipients.formUnion(groupMembership.invitedMembers)
            }
            currentValidRecipients.remove(localIdentifiers.aciAddress)
            if let localPni = localIdentifiers.pni {
                currentValidRecipients.remove(SignalServiceAddress(localPni))
            }
            recipientAddresses.formIntersection(currentValidRecipients)

            let recipientStore = RecipientStore()
            let blockedAddresses = recipientStore.fetchBlockedRecipients(tx: tx).map(\.address)
            recipientAddresses.subtract(blockedAddresses)

            return Array(recipientAddresses)
        } else if let contactAddress = (thread as? TSContactThread)?.contactAddress {
            // Treat 1:1 sends to blocked contacts as failures.
            // If we block a user, don't send 1:1 messages to them. The UI
            // should prevent this from occurring, but in some edge cases
            // you might, for example, have a pending outgoing message when
            // you block them.
            if SSKEnvironment.shared.blockingManagerRef.isAddressBlocked(contactAddress, transaction: tx) {
                Logger.info("Skipping 1:1 send to blocked contact: \(contactAddress).")
                throw MessageSenderError.blockedContactRecipient
            } else {
                return [contactAddress]
            }
        } else {
            // Send to the intersection of:
            //
            // * "sending" recipients of the message.
            // * recipients of the thread
            //
            // I.e. try to send a message IFF:
            //
            // * The recipient was part of the thread when the message was first tried to be sent.
            // * The recipient is still part of the thread.
            // * The recipient is in the "sending" state.

            var recipientAddresses = Set(message.sendingRecipientAddresses())

            // Only send to members in the latest known thread recipients list.
            let currentValidThreadRecipients = thread.recipientAddresses(with: tx)

            recipientAddresses.formIntersection(currentValidThreadRecipients)

            let recipientStore = RecipientStore()
            let blockedAddresses = recipientStore.fetchBlockedRecipients(tx: tx).map(\.address)
            recipientAddresses.subtract(blockedAddresses)

            recipientAddresses.remove(localIdentifiers.aciAddress)
            if let localPni = localIdentifiers.pni {
                recipientAddresses.remove(SignalServiceAddress(localPni))
            }

            return Array(recipientAddresses)
        }
    }

    private static func partitionAddresses(_ addresses: [SignalServiceAddress]) -> ([ServiceId], [E164]) {
        var serviceIds = [ServiceId]()
        var phoneNumbers = [E164]()

        for address in addresses {
            if let serviceId = address.serviceId {
                serviceIds.append(serviceId)
            } else if let phoneNumber = address.e164 {
                phoneNumbers.append(phoneNumber)
            } else {
                owsFailDebug("Recipient has neither ServiceId nor E164.")
            }
        }

        return (serviceIds, phoneNumbers)
    }

    private func lookUpPhoneNumbers(_ phoneNumbers: [E164]) async throws {
        _ = try await SSKEnvironment.shared.contactDiscoveryManagerRef.lookUp(
            phoneNumbers: Set(phoneNumbers.lazy.map { $0.stringValue }),
            mode: .outgoingMessage,
        )
    }

    private func sendPreparedMessage(_ message: any SendableMessage) async throws -> SendMessageFailure? {
        if DependenciesBridge.shared.appExpiry.isExpired(now: Date()) {
            throw AppExpiredError()
        }
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        var registeredState = try tsAccountManager.registeredStateWithMaybeSneakyTransaction()
        if let message = message as? TSOutgoingMessage, !(message is TransientOutgoingMessage) {
            let databaseStorage = SSKEnvironment.shared.databaseStorageRef
            let latestCopy = databaseStorage.read { tx in
                return TSInteraction.fetchViaCache(uniqueId: message.uniqueId, transaction: tx) as? TSOutgoingMessage
            }
            guard let latestCopy, !latestCopy.wasRemotelyDeleted else {
                throw MessageDeletedBeforeSentError()
            }
        }
        if DebugFlags.messageSendsFail.get() {
            throw OWSGenericError("failure toggle is enabled")
        }
        try await waitForPreKeyRotationIfNeeded(registeredState: registeredState)
        let udManager = SSKEnvironment.shared.udManagerRef
        let senderCertificates = try await udManager.fetchSenderCertificates()
        registeredState = try tsAccountManager.registeredStateWithMaybeSneakyTransaction()
        guard let localDeviceId = tsAccountManager.storedDeviceIdWithMaybeTransaction.ifValid else {
            throw OWSGenericError("missing local device id")
        }
        // Send the message.
        let sendResult = await Result(catching: {
            return try await sendPreparedMessage(
                message,
                recoveryState: OuterRecoveryState(),
                senderCertificates: senderCertificates,
                localIdentifiers: registeredState.localIdentifiers,
                localDeviceId: localDeviceId,
            )
        })

        // Send the sync message if it...
        let shouldSendSyncMessage: Bool
        if case .success(let result) = sendResult, result.sendMessageFailure == nil {
            // succeeded overall...
            shouldSendSyncMessage = true
        } else {
            // or for any recipient.
            shouldSendSyncMessage = message.wasSentToAnyRecipient
        }
        let syncResult: Result<Void, any Error>?
        if shouldSendSyncMessage {
            syncResult = await Result(catching: {
                try await handleMessageSentLocally(
                    message,
                    sendResult: sendResult,
                    localIdentifiers: registeredState.localIdentifiers,
                    localDeviceId: localDeviceId,
                )
            })
        } else {
            syncResult = nil
        }

        // If we encountered an error when sending, return that.
        if let sendFailure = try sendResult.get().sendMessageFailure {
            return sendFailure
        }
        // If we didn't, then we must have tried to send a sync message.
        owsPrecondition(shouldSendSyncMessage)

        // Otherwise, if only the sync message failed, return that.
        try syncResult?.get()
        return nil
    }

    private enum SendMessageNextAction {
        /// Look up missing phone numbers & then try sending again.
        case lookUpPhoneNumbersAndTryAgain([E164])

        /// There's nothing to be sent; return an early result. NOTE: We might still
        /// need to send a sync transcript.
        case skipSend(SendPreparedMessageResult)

        /// Fetch a new set of GSEs & then try sending again.
        case fetchGroupSendEndorsementsAndTryAgain(GroupSecretParams)

        /// Perform the `sendPreparedMessage` step.
        case sendPreparedMessage(PreparedState)

        struct PreparedState {
            let serializedMessage: SerializedMessage
            let thread: TSThread
            let fanoutRecipients: Set<ServiceId>
            let sendViaSenderKey: (@Sendable () async -> [(ServiceId, any Error)])?
            let senderCertificate: SenderCertificate
            let udAccess: [Aci: OWSUDAccess]
            let endorsements: GroupSendEndorsements?
            let localIdentifiers: LocalIdentifiers
            let localDeviceId: DeviceId
        }
    }

    /// Certain errors are "correctable" and result in immediate retries. For
    /// example, if there's a newly-added device, we should encrypt the message
    /// for that device and try to send it immediately. However, some of these
    /// errors can *theoretically* happen ad nauseam (but they shouldn't). To
    /// avoid tight retry loops, we handle them immediately just once and then
    /// use the standard retry logic if they happen repeatedly.
    private struct OuterRecoveryState {
        var canLookUpPhoneNumbers = true
        var canRefreshExpiringGroupSendEndorsements = true
        var canUseMultiRecipientSealedSender = true
        var canHandleMultiRecipientMismatchedDevices = true

        func mutated(_ block: (inout Self) -> Void) -> Self {
            var mutableSelf = self
            block(&mutableSelf)
            return mutableSelf
        }
    }

    private struct SendPreparedMessageResult {
        let isNoteToSelf: Bool
        let sendMessageFailure: SendMessageFailure?
    }

    private func sendPreparedMessage(
        _ message: any SendableMessage,
        recoveryState: OuterRecoveryState,
        senderCertificates: SenderCertificates,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async throws -> SendPreparedMessageResult {
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let nextAction = try await databaseStorage.awaitableWrite { tx -> SendMessageNextAction in
            guard let thread = message.thread(tx: tx) else {
                throw MessageSenderError.threadMissing
            }

            try checkIfCanSendMessage(message, toThread: thread)

            let proposedAddresses = try self.unsentRecipients(of: message, in: thread, localIdentifiers: localIdentifiers, tx: tx)
            let (serviceIds, phoneNumbersToFetch) = Self.partitionAddresses(proposedAddresses)

            // If we haven't yet tried to look up phone numbers, send an asynchronous
            // request to look up phone numbers, and then try to go through this logic
            // *again* in a new transaction. Things may change for that subsequent
            // attempt, and if there's still missing phone numbers at that point, we'll
            // skip them for this message.
            if recoveryState.canLookUpPhoneNumbers, !phoneNumbersToFetch.isEmpty {
                return .lookUpPhoneNumbersAndTryAgain(phoneNumbersToFetch)
            }

            self.markSkippedRecipients(of: message, sendingRecipients: serviceIds, tx: tx)

            // In the "self-send" aka "Note to Self" special case, we only need to send
            // certain kinds of messages. (In particular, regular data messages are
            // sent via their implicit sync message only.)
            // TODO: Consider combining this with SyncTranscriptableMessage.
            if
                let contactThread = thread as? TSContactThread,
                contactThread.contactAddress == localIdentifiers.aciAddress,
                !(message is OutgoingSyncMessage),
                !(message is OutgoingCallMessage),
                !(message is OutgoingResendRequest),
                !(message is OWSOutgoingResendResponse)
            {
                owsAssertDebug(serviceIds.count == 1)
                // Don't mark self-sent messages as read (or sent) until the sync transcript is sent.
                return .skipSend(SendPreparedMessageResult(isNoteToSelf: true, sendMessageFailure: nil))
            }

            if serviceIds.isEmpty {
                // All recipients are already sent or can be skipped.
                return .skipSend(SendPreparedMessageResult(isNoteToSelf: false, sendMessageFailure: nil))
            }

            let serializedMessage = try self.buildAndRecordMessage(message, in: thread, tx: tx)

            let senderCertificate = { () -> SenderCertificate? in
                let udManager = SSKEnvironment.shared.udManagerRef
                switch udManager.phoneNumberSharingMode(tx: tx).orDefault {
                case .everybody:
                    return senderCertificates.defaultCert
                case .nobody:
                    return senderCertificates.uuidOnlyCert
                }
            }()
            guard let senderCertificate else {
                throw OWSAssertionError("can't send without a valid sender certificate")
            }

            let udAccessMap = self.fetchSealedSenderAccess(
                for: serviceIds.compactMap { $0 as? Aci },
                senderCertificate: senderCertificate,
                localIdentifiers: localIdentifiers,
                tx: tx,
            )

            let endorsements: GroupSendEndorsements?
            do {
                if let secretParams = try? ((thread as? TSGroupThread)?.groupModel as? TSGroupModelV2)?.secretParams() {
                    endorsements = try fetchEndorsements(secretParams: secretParams, tx: tx)
                    if
                        recoveryState.canRefreshExpiringGroupSendEndorsements,
                        GroupSendEndorsements.willExpireSoon(expirationDate: endorsements?.expiration)
                    {
                        Logger.warn("Refetching GSEs for \(thread.logString) that are missing or about to expire.")
                        return .fetchGroupSendEndorsementsAndTryAgain(secretParams)
                    }
                } else {
                    endorsements = nil
                }
            } catch {
                owsFailDebug("Continuing without GSEs that couldn't be fetched: \(error)")
                endorsements = nil
            }

            let senderKeyRecipients: Set<ServiceId>
            let sendViaSenderKey: (@Sendable () async -> [(ServiceId, any Error)])?
            if thread.usesSenderKey {
                do throws(OWSAssertionError) {
                    guard recoveryState.canUseMultiRecipientSealedSender else {
                        throw OWSAssertionError("Can't use Sender Key because of a prior failure.")
                    }
                    (senderKeyRecipients, sendViaSenderKey) = try self.prepareSenderKeyMessageSend(
                        for: serviceIds,
                        in: thread,
                        message: message,
                        serializedMessage: serializedMessage,
                        endorsements: endorsements,
                        udAccessMap: udAccessMap,
                        senderCertificate: senderCertificate,
                        localIdentifiers: localIdentifiers,
                        localDeviceId: localDeviceId,
                        tx: tx,
                    )
                } catch {
                    senderKeyRecipients = []
                    sendViaSenderKey = nil

                    let notificationPresenter = SSKEnvironment.shared.notificationPresenterRef
                    notificationPresenter.notifyTestPopulation(ofErrorMessage: error.description)
                }
            } else {
                senderKeyRecipients = []
                sendViaSenderKey = nil
            }

            return .sendPreparedMessage(SendMessageNextAction.PreparedState(
                serializedMessage: serializedMessage,
                thread: thread,
                fanoutRecipients: Set(serviceIds).subtracting(senderKeyRecipients),
                sendViaSenderKey: sendViaSenderKey,
                senderCertificate: senderCertificate,
                udAccess: udAccessMap,
                endorsements: endorsements,
                localIdentifiers: localIdentifiers,
                localDeviceId: localDeviceId,
            ))
        }

        let retryRecoveryState: OuterRecoveryState

        switch nextAction {
        case .skipSend(let result):
            return result
        case .lookUpPhoneNumbersAndTryAgain(let phoneNumbers):
            try await lookUpPhoneNumbers(phoneNumbers)
            retryRecoveryState = recoveryState.mutated({ $0.canLookUpPhoneNumbers = false })
        case .fetchGroupSendEndorsementsAndTryAgain(let secretParams):
            do {
                try await SSKEnvironment.shared.groupV2UpdatesRef.refreshGroup(secretParams: secretParams)
            } catch {
                let groupId = try secretParams.getPublicParams().getGroupIdentifier()
                Logger.warn("Couldn't refresh \(groupId) to fetch GSEs: \(error)")
                // If we hit a network failure, assume fanout message sends will also fail,
                // so don't bother fanning out. Just wait.
                if error.isNetworkFailureOrTimeout {
                    throw error
                }
                // Otherwise, continue anyways. We'll fall back to a fanout when retrying,
                // and that should avoid blocking sends on weird groups edge cases.
            }
            retryRecoveryState = recoveryState.mutated({ $0.canRefreshExpiringGroupSendEndorsements = false })
        case .sendPreparedMessage(let state):
            let perRecipientErrors = await sendPreparedMessage(
                message: message,
                serializedMessage: state.serializedMessage,
                in: state.thread,
                viaFanoutTo: state.fanoutRecipients,
                viaSenderKey: state.sendViaSenderKey,
                senderCertificate: state.senderCertificate,
                udAccess: state.udAccess,
                endorsements: state.endorsements,
                localIdentifiers: state.localIdentifiers,
                localDeviceId: state.localDeviceId,
            )
            let sendMessageFailure: SendMessageFailure?
            if perRecipientErrors.isEmpty {
                sendMessageFailure = nil
            } else {
                sendMessageFailure = try await handleSendFailure(
                    message: message,
                    thread: state.thread,
                    perRecipientErrors: perRecipientErrors,
                )
            }
            if let sendMessageFailure {
                if sendMessageFailure.containsAny(of: .invalidAuthHeader) {
                    retryRecoveryState = recoveryState.mutated({ $0.canUseMultiRecipientSealedSender = false })
                    break
                }
                if recoveryState.canHandleMultiRecipientMismatchedDevices, sendMessageFailure.containsAny(of: .mismatchedDevices) {
                    retryRecoveryState = recoveryState.mutated({ $0.canHandleMultiRecipientMismatchedDevices = false })
                    break
                }
            }
            return SendPreparedMessageResult(isNoteToSelf: false, sendMessageFailure: sendMessageFailure)
        }

        return try await sendPreparedMessage(
            message,
            recoveryState: retryRecoveryState,
            senderCertificates: senderCertificates,
            localIdentifiers: localIdentifiers,
            localDeviceId: localDeviceId,
        )
    }

    private func checkIfCanSendMessage(_ message: any SendableMessage, toThread thread: TSThread) throws {
        if let thread = thread as? TSGroupThread {
            // We can't send any messages to GV1 threads.
            guard let groupModel = thread.groupModel as? TSGroupModelV2 else {
                throw OWSGenericError("can't send to gv1 thread")
            }
            // Allow group update messages for leaving groups.
            if !(message is OutgoingGroupUpdateMessage) {
                // We can't send messages to GV2 threads if we're not a member.
                guard groupModel.groupMembership.isLocalUserFullMember else {
                    throw OWSGenericError("can't send because we're not a member")
                }

                guard !groupModel.isTerminated else {
                    throw OWSGenericError("can't send because group is ended")
                }

                // We can't send most messages to GV2 "announcement-only" threads if we're
                // not an admin. See also `processFlaglessDataMessage`.
                guard
                    !groupModel.isAnnouncementsOnly
                    || (message is OutgoingReactionMessage)
                    || (message is OutgoingPollVoteMessage)
                    || (message is OutgoingDeleteMessage)
                    || groupModel.groupMembership.isLocalUserFullMemberAndAdministrator
                else {
                    throw OWSGenericError("can't send because we're not an admin")
                }
            }
        }
        // If we reach this point, we can send the message.
    }

    private func sendPreparedMessage(
        message: any SendableMessage,
        serializedMessage: SerializedMessage,
        in thread: TSThread,
        viaFanoutTo fanoutRecipients: Set<ServiceId>,
        viaSenderKey sendViaSenderKey: (@Sendable () async -> [(ServiceId, any Error)])?,
        senderCertificate: SenderCertificate,
        udAccess sendingAccessMap: [Aci: OWSUDAccess],
        endorsements: GroupSendEndorsements?,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async -> [(ServiceId, any Error)] {
        // Both types are Arrays because Sender Key Tasks may return N errors when
        // sending to N participants. (Fanout Tasks always send to one recipient
        // and will therefore return either no error or exactly one error.)
        return await withTaskGroup(
            of: [(ServiceId, any Error)].self,
            returning: [(ServiceId, any Error)].self,
        ) { taskGroup in
            if let sendViaSenderKey {
                taskGroup.addTask(operation: sendViaSenderKey)
            }

            // Perform an "OWSMessageSend" for each non-senderKey recipient.
            for serviceId in fanoutRecipients {
                let messageSend = OWSMessageSend(
                    message: message,
                    plaintextContent: serializedMessage.plaintextData,
                    plaintextPayloadId: serializedMessage.payloadId,
                    thread: thread,
                    serviceId: serviceId,
                    localIdentifiers: localIdentifiers,
                    localDeviceId: localDeviceId,
                )
                var sealedSenderParameters = SealedSenderParameters(
                    message: message,
                    senderCertificate: senderCertificate,
                    unidentifiedAccess: (serviceId as? Aci).flatMap({
                        return SealedSenderParameters.UnidentifiedAccess(aci: $0, value: sendingAccessMap[$0])
                    }),
                    endorsement: endorsements?.tokenBuilder(forServiceId: serviceId),
                )
                if localIdentifiers.contains(serviceId: serviceId) {
                    owsAssertDebug(sealedSenderParameters == nil, "Can't use Sealed Sender for ourselves.")
                    sealedSenderParameters = nil
                }
                taskGroup.addTask {
                    do {
                        try await self.performMessageSend(messageSend, sealedSenderParameters: sealedSenderParameters)
                        return []
                    } catch {
                        return [(messageSend.serviceId, error)]
                    }
                }
            }

            return await taskGroup.reduce(into: [], { $0.append(contentsOf: $1) })
        }
    }

    private func fetchSealedSenderAccess(
        for acis: [Aci],
        senderCertificate: SenderCertificate,
        localIdentifiers: LocalIdentifiers,
        tx: DBReadTransaction,
    ) -> [Aci: OWSUDAccess] {
        var result = [Aci: OWSUDAccess]()
        for aci in acis {
            if localIdentifiers.contains(serviceId: aci) {
                continue
            }
            result[aci] = SSKEnvironment.shared.udManagerRef.udAccess(for: aci, tx: tx)
        }
        return result
    }

    private func fetchEndorsements(secretParams: GroupSecretParams, tx: DBReadTransaction) throws -> GroupSendEndorsements? {
        let groupId = try secretParams.getPublicParams().getGroupIdentifier()
        guard let groupRowId = GroupStore().fetchRowId(forGroupId: groupId, tx: tx) else {
            return nil
        }
        let combinedRecord = groupSendEndorsementStore.fetchCombinedEndorsement(groupRowId: groupRowId, tx: tx)
        guard let combinedRecord else {
            return nil
        }
        let combinedEndorsement = try GroupSendEndorsement(contents: combinedRecord.endorsement)

        var individualEndorsements = [ServiceId: GroupSendEndorsement]()
        for record in groupSendEndorsementStore.fetchIndividualEndorsements(groupRowId: groupRowId, tx: tx) {
            let endorsement = try GroupSendEndorsement(contents: record.endorsement)
            let recipient = RecipientStore().fetchRecipient(rowId: record.recipientId, tx: tx)
            guard let recipient else {
                throw OWSAssertionError("Missing Recipient that must exist.")
            }
            guard let serviceId = recipient.aci ?? recipient.pni else {
                throw OWSAssertionError("Missing ServiceId that must exist.")
            }
            individualEndorsements[serviceId] = endorsement
        }
        return GroupSendEndorsements(
            secretParams: secretParams,
            expiration: combinedRecord.expiration,
            combined: combinedEndorsement,
            individual: individualEndorsements,
        )
    }

    private func handleSendFailure(
        message: any SendableMessage,
        thread: TSThread,
        perRecipientErrors allErrors: [(serviceId: ServiceId, error: any Error)],
    ) async throws -> SendMessageFailure? {
        var skippedRecipients = [ServiceId]()
        var filteredErrors = [(serviceId: ServiceId, error: any Error)]()

        for (serviceId, error) in allErrors {
            // If we're sending a group message to an account that doesn't exist, we
            // mark them as "Skipped" rather than fail the entire operation.
            if !(thread is TSContactThread), error is MessageSenderNoSuchSignalRecipientError {
                skippedRecipients.append(serviceId)
                continue
            }
            // If we're deleting our account and run into a rate limit, we mark them as
            // "Skipped" because the group update is best-effort and this mimics the
            // behavior of a user-initiated manual retry for the account deletion.
            if (message as? OutgoingGroupUpdateMessage)?.isDeletingAccount == true, error is AccountChecker.RateLimitError {
                skippedRecipients.append(serviceId)
                continue
            }
            filteredErrors.append((serviceId, error))
        }

        // Record the individual error for each "failed" recipient.
        await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { tx in
            if !skippedRecipients.isEmpty {
                message.updateWithSkippedRecipients(skippedRecipients.map { SignalServiceAddress($0) }, tx: tx)
            }
            if !filteredErrors.isEmpty {
                message.updateWithFailedRecipients(filteredErrors, tx: tx)
                self.normalizeRecipientStatesIfNeeded(message: message, recipientErrors: filteredErrors, tx: tx)
            }
        }

        // If we only received errors that we should ignore, consider this send a
        // success, unless the message could not be sent to any recipient.
        guard let sendMessageFailure = SendMessageFailure(recipientErrors: filteredErrors) else {
            if message.sentRecipientAddresses().count == 0 {
                throw MessageSenderErrorNoValidRecipients()
            }
            return nil
        }

        return sendMessageFailure
    }

    static func isRetryableError(_ error: any Error) -> Bool {
        if error.isRetryable, error.httpStatusCode != 508 {
            return true
        }
        if error.httpStatusCode == 429 {
            return true
        }
        if case SignalError.rateLimitedError(retryAfter: _, message: _) = error {
            return true
        }
        if error is AccountChecker.RateLimitError {
            return true
        }
        return false
    }

    private func normalizeRecipientStatesIfNeeded(
        message: any SendableMessage,
        recipientErrors: some Sequence<(serviceId: ServiceId, error: Error)>,
        tx: DBWriteTransaction,
    ) {
        guard
            recipientErrors.contains(where: {
                switch $0.error {
                case RecipientIdError.mustNotUsePniBecauseAciExists:
                    return true
                default:
                    return false
                }
            })
        else {
            return
        }
        let recipientStateMerger = RecipientStateMerger(
            recipientStore: RecipientStore(),
            signalServiceAddressCache: SSKEnvironment.shared.signalServiceAddressCacheRef,
        )
        message.anyUpdateOutgoingMessage(transaction: tx) { message in
            recipientStateMerger.normalize(&message.recipientAddressStates, tx: tx)
        }
    }

    /// Sending a reply to a hidden recipient unhides them. But how we
    /// define "reply" is not inclusive of all outgoing messages. We unhide
    /// when the message indicates the user's intent to resume association
    /// with the hidden recipient.
    ///
    /// It is important to be conservative about which messages unhide a
    /// recipient. It is far better to not unhide when should than to
    /// unhide when we should not.
    private func shouldMessageSendUnhideRecipient(_ message: any SendableMessage, tx: DBReadTransaction) -> Bool {
        if
            message.shouldBeSaved,
            let rowId = message.sqliteRowId,
            // Its a persisted message; check if its renderable
            message.insertedMessageHasRenderableContent(rowId: rowId, tx: tx)
        {
            return true
        }
        if message is OutgoingReactionMessage {
            return true
        }
        if
            let message = message as? OutgoingCallMessage,
            /// OWSOutgoingCallMessages include not only calling
            /// someone (ie, an "offer message"), but also sending
            /// hangup messages, busy messages, and other kinds of
            /// call-related "messages" that do not indicate the
            /// sender's intent to resume association with a recipient.
            case .offerMessage = message.messageType
        {
            return true
        }
        return false
    }

    // TODO: Remove Result<...> from the sendResult parameter.
    private func handleMessageSentLocally(
        _ message: any SendableMessage,
        sendResult: Result<SendPreparedMessageResult, any Error>,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async throws {
        await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { tx in
            if
                let thread = message.thread(tx: tx) as? TSContactThread,
                self.shouldMessageSendUnhideRecipient(message, tx: tx),
                !localIdentifiers.aciAddress.isEqualToAddress(thread.contactAddress)
            {
                DependenciesBridge.shared.recipientHidingManager.removeHiddenRecipient(
                    thread.contactAddress,
                    wasLocallyInitiated: true,
                    tx: tx,
                )
            }
        }

        await completeViewOnceMessageIfNeeded(message)

        try await sendSyncTranscriptIfNeeded(forMessage: message, localIdentifiers: localIdentifiers, localDeviceId: localDeviceId)

        // Don't mark self-sent messages as read (or sent) until the sync
        // transcript is sent.
        //
        // NOTE: This only applies to the 'note to self' conversation.
        if let sendResult = try? sendResult.get() {
            await markNoteToSelfMessageAsReadAndViewedIfNecessary(
                message,
                sendResult: sendResult,
                localIdentifiers: localIdentifiers,
                localDeviceId: localDeviceId,
            )
        }
    }

    private func completeViewOnceMessageIfNeeded(_ message: any SendableMessage) async {
        // View once messages are never transient (transient messages don't have
        // attachments AND they're deleted immediately after being sent).
        guard let message = message as? TSOutgoingMessage, !(message is TransientOutgoingMessage) else {
            return
        }
        // Don't refetch the message unless it's view once; most messages won't be
        // and are thus able to avoid an expensive read operation.
        guard message.isViewOnceMessage else {
            return
        }
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        await databaseStorage.awaitableWrite { tx in
            let latestMessage = TSInteraction.fetchViaCache(uniqueId: message.uniqueId, transaction: tx)
            guard let latestMessage = latestMessage as? TSOutgoingMessage else {
                Logger.warn("Could not update expiration for deleted message.")
                return
            }
            ViewOnceMessages.completeIfNecessary(message: latestMessage, transaction: tx)
        }
    }

    private func sendSyncTranscriptIfNeeded(
        forMessage message: any SendableMessage,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async throws {
        guard message.shouldSyncTranscript() else {
            return
        }
        try await sendSyncTranscript(forMessage: message, localIdentifiers: localIdentifiers, localDeviceId: localDeviceId)
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        await databaseStorage.awaitableWrite { tx in
            message.update(withHasSyncedTranscript: true, transaction: tx)
        }
    }

    private func sendSyncTranscript(
        forMessage message: any SendableMessage,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async throws {
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let messageSend = try await databaseStorage.awaitableWrite { tx in
            let localThread = TSContactThread.getOrCreateThread(withContactAddress: localIdentifiers.aciAddress, transaction: tx)

            let transcript = try message.buildSyncTranscriptMessage(localThread: localThread, tx: tx)

            let serializedMessage = try buildAndRecordMessage(transcript, in: localThread, tx: tx)

            return OWSMessageSend(
                message: transcript,
                plaintextContent: serializedMessage.plaintextData,
                plaintextPayloadId: serializedMessage.payloadId,
                thread: localThread,
                serviceId: localIdentifiers.aci,
                localIdentifiers: localIdentifiers,
                localDeviceId: localDeviceId,
            )
        }
        try await performMessageSend(messageSend, sealedSenderParameters: nil)
    }

    // TODO: Remove this method; it won't be necessary with modern receipts.
    private func markNoteToSelfMessageAsReadAndViewedIfNecessary(
        _ message: any SendableMessage,
        sendResult: SendPreparedMessageResult,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async {
        // Non-TSOutgoingMessage/"normal" messages never have receipts and thus
        // never need to be marked as read/viewed. However, some transient messages
        // pass through receipt updates to a corresponding "normal" message and
        // thus require receipts.
        guard let message = message as? TSOutgoingMessage, !(message is OutgoingSyncMessage) else {
            return
        }
        // Non-Note to Self messages don't require Note to Self treatment.
        guard sendResult.isNoteToSelf else {
            return
        }
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        owsAssertDebug(message.recipientAddresses().count == 1)
        await databaseStorage.awaitableWrite { tx in
            for sendingAddress in message.sendingRecipientAddresses() {
                message.update(
                    withReadRecipient: sendingAddress,
                    deviceId: localDeviceId,
                    readTimestamp: message.timestamp,
                    localIdentifiers: localIdentifiers,
                    tx: tx,
                )
                if message.isVoiceMessage || message.isViewOnceMessage {
                    message.update(
                        withViewedRecipient: sendingAddress,
                        deviceId: localDeviceId,
                        viewedTimestamp: message.timestamp,
                        localIdentifiers: localIdentifiers,
                        tx: tx,
                    )
                }
            }
        }
    }

    // MARK: - Performing Message Sends

    struct SerializedMessage {
        let plaintextData: Data
        let payloadId: Int64?
    }

    func buildAndRecordMessage(
        _ message: any SendableMessage,
        in thread: TSThread,
        tx: DBWriteTransaction,
    ) throws -> SerializedMessage {
        let plaintextData = try message.buildPlaintextData(inThread: thread, tx: tx)
        let messageSendLog = SSKEnvironment.shared.messageSendLogRef
        let payloadId = messageSendLog.recordPayload(plaintextData, for: message, tx: tx)
        return SerializedMessage(plaintextData: plaintextData, payloadId: payloadId)
    }

    private struct InnerRecoveryState {
        var canHandleMismatchedDevices = true
        var canHandleCaptcha = true

        func mutated(_ block: (inout Self) -> Void) -> Self {
            var mutableSelf = self
            block(&mutableSelf)
            return mutableSelf
        }
    }

    private let sendQueues = KeyedConcurrentTaskQueue<ServiceId>(concurrentLimitPerKey: 1)

    @discardableResult
    func performMessageSend(
        _ messageSend: OWSMessageSend,
        sealedSenderParameters: SealedSenderParameters?,
    ) async throws -> [SentDeviceMessage] {
        return try await sendQueues.runWithThrowingTask(forKey: messageSend.serviceId) {
            return try await performMessageSendAttempt(
                messageSend,
                recoveryState: InnerRecoveryState(),
                sealedSenderParameters: sealedSenderParameters,
            )
        }
    }

    private func performMessageSendAttempt(
        _ messageSend: OWSMessageSend,
        recoveryState: InnerRecoveryState,
        sealedSenderParameters: SealedSenderParameters?,
    ) async throws -> [SentDeviceMessage] {
        let message = messageSend.message
        let serviceId = messageSend.serviceId

        Logger.info("Sending message: \(type(of: message)); timestamp: \(message.timestamp); serviceId: \(serviceId)")

        let retryRecoveryState: InnerRecoveryState
        do {
            if messageSend.isSelfSend {
                owsAssertDebug(!(messageSend.serviceId is Pni), "Shouldn't send \(type(of: message)) to \(messageSend.serviceId)")
            }

            var deviceMessages = try await buildDeviceMessages(
                messageSend: messageSend,
                sealedSenderParameters: sealedSenderParameters,
            )
            if deviceMessages.isEmpty {
                if messageSend.isSelfSend {
                    // This emulates the completion logic of an actual successful send (see below).
                    await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { tx in
                        message.updateWithSkippedRecipients([SignalServiceAddress(messageSend.serviceId)], tx: tx)
                    }
                    return []
                }
                if !(messageSend.thread is TSContactThread) {
                    try checkIfAccountExistsUsingCache(serviceId: messageSend.serviceId)
                }
                try await checkIfAccountExists(
                    serviceId: messageSend.serviceId,
                    localIdentifiers: messageSend.localIdentifiers,
                )
                deviceMessages = try await buildDeviceMessages(
                    messageSend: messageSend,
                    sealedSenderParameters: sealedSenderParameters,
                )
            }

            return try await sendDeviceMessages(
                deviceMessages,
                messageSend: messageSend,
                sealedSenderParameters: sealedSenderParameters,
            )
        } catch SignalError.requestUnauthorized where sealedSenderParameters != nil, RequestMakerUDAuthError.udAuthFailure {
            owsPrecondition(sealedSenderParameters != nil)
            // This failure can happen on pre key fetches or message sends.
            return try await performMessageSendAttempt(
                messageSend,
                recoveryState: recoveryState,
                sealedSenderParameters: nil, // Retry as an unsealed send.
            )
        } catch SignalError.mismatchedDevices where recoveryState.canHandleMismatchedDevices {
            retryRecoveryState = recoveryState.mutated({ $0.canHandleMismatchedDevices = false })
        } catch SignalError.rateLimitChallengeError where recoveryState.canHandleCaptcha {
            retryRecoveryState = recoveryState.mutated({ $0.canHandleCaptcha = false })
        }
        return try await performMessageSendAttempt(
            messageSend,
            recoveryState: retryRecoveryState,
            sealedSenderParameters: sealedSenderParameters,
        )
    }

    private let nonExistentAccountCache = AtomicValue([ServiceId: MonotonicDate](), lock: .init())

    private func checkIfAccountExists(serviceId: ServiceId, localIdentifiers: LocalIdentifiers) async throws {
        if !(try await self.accountChecker.checkIfAccountExists(serviceId: serviceId, localIdentifiers: localIdentifiers)) {
            nonExistentAccountCache.update { $0[serviceId] = MonotonicDate() }
            throw MessageSenderNoSuchSignalRecipientError()
        }
    }

    private func checkIfAccountExistsUsingCache(serviceId: ServiceId) throws {
        let mostRecentErrorDate = nonExistentAccountCache.update { $0[serviceId] }
        guard let mostRecentErrorDate else {
            return
        }
        let timeSinceMostRecentError = MonotonicDate() - mostRecentErrorDate
        if timeSinceMostRecentError.seconds < (6 * TimeInterval.hour) {
            throw MessageSenderNoSuchSignalRecipientError()
        }
    }

    private func buildDeviceMessages(
        messageSend: OWSMessageSend,
        sealedSenderParameters: SealedSenderParameters?,
    ) async throws -> [DeviceMessage] {
        return try await buildDeviceMessages(
            serviceId: messageSend.serviceId,
            encryptionStyle: messageSend.message.encryptionStyle,
            buildPlaintextContent: { _, _ in messageSend.plaintextContent },
            isTransient: messageSend.message.isOnline || (messageSend.message as? OutgoingSenderKeyDistributionMessage)?.isSentOnBehalfOfOnlineMessage == true,
            sealedSenderParameters: sealedSenderParameters,
            localIdentifiers: messageSend.localIdentifiers,
            localDeviceId: messageSend.localDeviceId,
        )
    }

    /// Builds ``DeviceMessage``s for a recipient.
    ///
    /// This method is heavily optimized for the fast path where a session
    /// already exists for all of the recipient's devices.
    ///
    /// - Parameters:
    ///   - serviceId: The recipient's ServiceId. This may be an ACI, a PNI, or
    ///   our own ACI. (It should never be our own PNI. Callers are expected to
    ///   enforce this invariant.)
    ///
    ///   - buildPlaintextContent: Constructs the plaintext content (i.e., the
    ///   content to be encrypted) for a given `DeviceId`. This block will be
    ///   invoked once for every `DeviceId` for which a `DeviceMessage` is
    ///   returned. It may also be invoked for `DeviceId`s which aren't returned
    ///   if we can't fetch pre keys for those devices.
    ///
    ///   - isTransient: If false (the standard behavior), this method will
    ///   issue network requests to fetch pre keys to establish missing Signal
    ///   Protocol sessions. (If we don't establish a Signal Protocol session
    ///   with `serviceId`, we can't send it ANY messages.) As a rate limiting
    ///   optimization, if true, this method will never make a network request;
    ///   it will either encrypt using already-available Signal Protocol
    ///   sessions or will throw an error.
    func buildDeviceMessages(
        serviceId: ServiceId,
        encryptionStyle: EncryptionStyle,
        buildPlaintextContent: (DeviceId, DBWriteTransaction) throws -> Data,
        isTransient: Bool,
        sealedSenderParameters: SealedSenderParameters?,
        localIdentifiers: LocalIdentifiers,
        localDeviceId: DeviceId,
    ) async throws -> [DeviceMessage] {
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let recipientStore = RecipientStore()

        var deviceMessages: [DeviceMessage]
        let missingSessionPlaintextContent: [DeviceId: Data]
        (deviceMessages, missingSessionPlaintextContent) = try await databaseStorage.awaitableWrite { tx -> ([DeviceMessage], [DeviceId: Data]) in
            let recipient = recipientStore.fetchRecipient(serviceId: serviceId, transaction: tx)

            guard let recipient, recipient.isRegistered else {
                return ([], [:])
            }

            var deviceIds = recipient.deviceIds

            if localIdentifiers.contains(serviceId: serviceId) {
                deviceIds.removeAll(where: { localDeviceId == $0 })
            }

            var deviceMessages = [DeviceMessage]()
            var missingSessionPlaintextContent = [DeviceId: Data]()
            for deviceId in deviceIds {
                let plaintextContent = try buildPlaintextContent(deviceId, tx)
                do {
                    deviceMessages.append(try self.buildDeviceMessage(
                        serviceId: serviceId,
                        deviceId: deviceId,
                        encryptionStyle: encryptionStyle,
                        plaintextContent: plaintextContent,
                        sealedSenderParameters: sealedSenderParameters,
                        localAci: localIdentifiers.aci,
                        localDeviceId: localDeviceId,
                        tx: tx,
                    ))
                } catch SignalError.sessionNotFound(_), SignalError.invalidState(_) {
                    missingSessionPlaintextContent[deviceId] = plaintextContent
                }
            }

            return (deviceMessages, missingSessionPlaintextContent)
        }

        if !missingSessionPlaintextContent.isEmpty {
            if isTransient {
                // When users re-register, we don't want transient messages (like typing
                // indicators) to cause users to hit the prekey fetch rate limit. So we
                // silently discard these message if there is no pre-existing session for
                // the recipient.
                throw MessageSenderNoSessionForTransientMessageError()
            }

            // If we don't have *any* sessions, we can do less work by asking the
            // server for all of them at the same time. (This also helps establish the
            // initial list of devices when contacting someone for the first time.)
            if deviceMessages.isEmpty {
                do {
                    try await createSession(
                        forServiceId: serviceId,
                        deviceId: .all,
                        localServiceId: localIdentifiers.aci,
                        localDeviceId: localDeviceId,
                        sealedSenderParameters: sealedSenderParameters,
                    )
                } catch where error.httpStatusCode == 404 {
                    try await handle404(serviceId: serviceId, localIdentifiers: localIdentifiers)
                }
            } else {
                try await withThrowingTaskGroup { taskGroup in
                    for (deviceId, _) in missingSessionPlaintextContent {
                        taskGroup.addTask {
                            do {
                                try await self.createSession(
                                    forServiceId: serviceId,
                                    deviceId: .specific(deviceId),
                                    localServiceId: localIdentifiers.aci,
                                    localDeviceId: localDeviceId,
                                    sealedSenderParameters: sealedSenderParameters,
                                )
                            } catch where error.httpStatusCode == 404 {
                                // If we have an invalid device exception, remove this device from the
                                // recipient and suppress the error.
                                await databaseStorage.awaitableWrite { tx in
                                    self.updateDevices(
                                        serviceId: serviceId,
                                        devicesToAdd: [],
                                        devicesToRemove: [deviceId],
                                        transaction: tx,
                                    )
                                }
                            }
                        }
                    }
                    try await taskGroup.waitForAll()
                }
            }

            deviceMessages += try await databaseStorage.awaitableWrite { tx -> [DeviceMessage] in
                // Re-fetch the list of deviceIds so that we can handle devices that get
                // added/removed when fetching pre keys. (We may learn about added/removed
                // devices when fetching keys for all devices, and we may learn about
                // removed devices when fetching keys for a specific device.)
                var deviceIds = recipientStore.fetchRecipient(serviceId: serviceId, transaction: tx)?.deviceIds ?? []
                if localIdentifiers.contains(serviceId: serviceId) {
                    deviceIds.removeAll(where: { localDeviceId == $0 })
                }

                let missingDeviceIds = Set(deviceIds).subtracting(deviceMessages.map(\.deviceId))

                return try missingDeviceIds.map {
                    do {
                        return try self.buildDeviceMessage(
                            serviceId: serviceId,
                            deviceId: $0,
                            encryptionStyle: encryptionStyle,
                            plaintextContent: missingSessionPlaintextContent[$0] ?? buildPlaintextContent($0, tx),
                            sealedSenderParameters: sealedSenderParameters,
                            localAci: localIdentifiers.aci,
                            localDeviceId: localDeviceId,
                            tx: tx,
                        )
                    } catch SignalError.sessionNotFound(_) {
                        // It's possible that we'll archive or delete a session we just created
                        // above before we reach this point. (For example, perhaps Storage Service
                        // will tell us that the account is no longer registered.) This should be
                        // rare, and we should be able to resolve any discrepancies by trying again
                        // with exponential backoff.
                        Logger.warn("Couldn't find session for \(serviceId) that we just created. Retrying…")
                        throw OWSRetryableMessageSenderError()
                    }
                }
            }
        }

        return deviceMessages
    }

    private func buildDeviceMessage(
        serviceId: ServiceId,
        deviceId: DeviceId,
        encryptionStyle: EncryptionStyle,
        plaintextContent: Data,
        sealedSenderParameters: SealedSenderParameters?,
        localAci: Aci,
        localDeviceId: DeviceId,
        tx: DBWriteTransaction,
    ) throws -> DeviceMessage {
        let signalProtocolStoreManager = DependenciesBridge.shared.signalProtocolStoreManager

        // This check is not necessary for the functioning of buildDeviceMessage; it's
        // instead here to make sure that we check hasCurrentState for the current session
        // on each send.  This allows us to guarantee that PQ protection is enabled on
        // all necessary sessions.
        if try validSession(for: serviceId, deviceId: deviceId, tx: tx) == nil {
            throw SignalError.sessionNotFound("")
        }

        do {
            switch encryptionStyle {
            case .whisper:
                return try self.encryptMessage(
                    plaintextContent: plaintextContent,
                    destinationServiceId: serviceId,
                    destinationDeviceId: deviceId,
                    localAci: localAci,
                    localDeviceId: localDeviceId,
                    sealedSenderParameters: sealedSenderParameters,
                    transaction: tx,
                )
            case .plaintext:
                return try self.wrapPlaintextMessage(
                    plaintextContent: plaintextContent,
                    serviceId: serviceId,
                    deviceId: deviceId,
                    sealedSenderParameters: sealedSenderParameters,
                    transaction: tx,
                )
            @unknown default:
                throw OWSAssertionError("Unrecognized encryption style")
            }
        } catch IdentityManagerError.identityKeyMismatchForOutgoingMessage {
            Logger.warn("Found identity key mismatch on outgoing message to \(serviceId).\(deviceId). Archiving session before retrying...")
            let aciSessionStore = signalProtocolStoreManager.signalProtocolStore(for: .aci).sessionStore
            aciSessionStore.archiveSession(forServiceId: serviceId, deviceId: deviceId, tx: tx)
            throw OWSRetryableMessageSenderError()
        } catch SignalError.untrustedIdentity {
            Logger.warn("Found untrusted identity on outgoing message to \(serviceId). Wrapping error and throwing...")
            throw UntrustedIdentityError(serviceId: serviceId)
        } catch {
            switch error {
            case SignalError.sessionNotFound:
                // Callers expect this error & handle it. They will report any anomalous failures.
                break
            case SignalError.invalidState:
                Logger.warn("archiving session due to invalid state: \(error)")
                let aciSessionStore = signalProtocolStoreManager.signalProtocolStore(for: .aci).sessionStore
                aciSessionStore.archiveSession(forServiceId: serviceId, deviceId: deviceId, tx: tx)
            default:
                Logger.warn("Failed to encrypt message \(error)")
            }
            throw error
        }
    }

    private func sendDeviceMessages(
        _ deviceMessages: [DeviceMessage],
        messageSend: OWSMessageSend,
        sealedSenderParameters: SealedSenderParameters?,
    ) async throws -> [SentDeviceMessage] {
        owsAssertDebug(!messageSend.message.isStorySend || sealedSenderParameters != nil, "Story messages must use Sealed Sender.")

        do {
            if let sealedSenderParameters {
                try await sendSealedDeviceMessages(
                    deviceMessages,
                    messageSend: messageSend,
                    sealedSenderParameters: sealedSenderParameters,
                )
            } else {
                try await sendUnsealedDeviceMessages(deviceMessages, messageSend: messageSend)
            }
            return await messageSendDidSucceed(
                messageSend,
                deviceMessages: deviceMessages,
                wasSentByUD: sealedSenderParameters != nil,
            )
        } catch {
            return try await messageSendDidFail(
                messageSend,
                responseError: error,
                sealedSenderParameters: sealedSenderParameters,
            )
        }
    }

    private func sendSealedDeviceMessages(
        _ deviceMessages: [DeviceMessage],
        messageSend: OWSMessageSend,
        sealedSenderParameters: SealedSenderParameters,
    ) async throws {
        var contents = [SingleOutboundSealedSenderMessage]()
        for deviceMessage in deviceMessages {
            switch deviceMessage {
            case .sealedSender(let message):
                contents.append(message)
            case .unsealed:
                throw OWSAssertionError("can't send unsealed message via sealed endpoint")
            }
        }

        // If it's a story, we always use story auth.
        if sealedSenderParameters.message.isStorySend {
            try await _sendSealedDeviceMessages(contents, messageSend: messageSend, auth: .story)
            return
        }

        var fallbackError: (any Error)?

        // Use a GSE if we have one; it's more likely to succeed.
        if let endorsement = sealedSenderParameters.endorsement {
            do {
                try await _sendSealedDeviceMessages(contents, messageSend: messageSend, auth: .groupSend(endorsement.build()))
                return
            } catch {
                switch error {
                case SignalError.requestUnauthorized:
                    // store this for now and try the next mechanism
                    fallbackError = error
                default:
                    throw error
                }
            }
        }

        if let unidentifiedAccess = sealedSenderParameters.unidentifiedAccess {
            do {
                try await _performUnidentifiedAccessRequest(unidentifiedAccess: unidentifiedAccess) {
                    try await _sendSealedDeviceMessages(contents, messageSend: messageSend, auth: $0)
                }
                return
            } catch {
                switch error {
                case SignalError.requestUnauthorized:
                    // store this for now and try the next mechanism
                    fallbackError = error
                default:
                    throw error
                }
            }
        }

        // We MUST have an error because SealedSenderParameters requires at least one mechanism.
        throw fallbackError!
    }

    private func _performUnidentifiedAccessRequest(
        unidentifiedAccess: SealedSenderParameters.UnidentifiedAccess,
        block: (UserBasedSendAuth) async throws -> Void,
    ) async throws {
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let profileFetcher = SSKEnvironment.shared.profileFetcherRef
        let udManager = SSKEnvironment.shared.udManagerRef

        do {
            try await block({
                switch unidentifiedAccess.value.mode {
                case .unknown, .enabled:
                    return .accessKey(unidentifiedAccess.value.key.keyData)
                case .unrestricted:
                    return .unrestrictedUnauthenticatedAccess
                }
            }())

            // If the request succeeds, and if the status is unknown, perform a profile
            // fetch to reconcile the status.
            if case .unknown = unidentifiedAccess.value.mode {
                Task {
                    _ = try? await profileFetcher.fetchProfile(for: unidentifiedAccess.aci)
                }
            }
        } catch {
            switch error {
            case SignalError.requestUnauthorized:
                let newAccessMode: UnidentifiedAccessMode
                switch unidentifiedAccess.value.mode {
                case .unrestricted:
                    // If it was unrestricted, we *might* have the right profile key.
                    newAccessMode = .unknown
                case .unknown, .enabled:
                    // If it was unknown, we may have tried the real key (if we had it) or a
                    // random key. In either of these cases, we don't want to try again because
                    // it won't work.
                    newAccessMode = .disabled
                }
                await databaseStorage.awaitableWrite { tx in
                    udManager.setUnidentifiedAccessMode(newAccessMode, for: unidentifiedAccess.aci, tx: tx)
                }
                Task {
                    _ = try? await profileFetcher.fetchProfile(for: unidentifiedAccess.aci)
                }
            default:
                break
            }
            throw error
        }
    }

    private func _sendSealedDeviceMessages(
        _ sealedMessages: [SingleOutboundSealedSenderMessage],
        messageSend: OWSMessageSend,
        auth: UserBasedSendAuth,
    ) async throws {
        let chatConnectionManager = DependenciesBridge.shared.chatConnectionManager

        try await chatConnectionManager.withUnauthService(.messages) {
            try await $0.sendMessage(
                to: messageSend.serviceId,
                timestamp: messageSend.message.timestamp,
                contents: sealedMessages,
                auth: auth,
                onlineOnly: messageSend.message.isOnline,
                urgent: messageSend.message.isUrgent,
            )
        }
    }

    private func sendUnsealedDeviceMessages(
        _ deviceMessages: [DeviceMessage],
        messageSend: OWSMessageSend,
    ) async throws {
        let chatConnectionManager = DependenciesBridge.shared.chatConnectionManager

        var unsealedMessages = [SingleOutboundUnsealedMessage]()
        for deviceMessage in deviceMessages {
            switch deviceMessage {
            case .unsealed(let message):
                unsealedMessages.append(message)
            case .sealedSender:
                throw OWSAssertionError("can't send sealed message via unsealed endpoint")
            }
        }

        try await chatConnectionManager.withAuthService(.messages) {
            if messageSend.isSelfSend {
                try await $0.sendSyncMessage(
                    timestamp: messageSend.message.timestamp,
                    contents: unsealedMessages,
                    urgent: messageSend.message.isUrgent,
                )
            } else {
                try await $0.sendMessage(
                    to: messageSend.serviceId,
                    timestamp: messageSend.message.timestamp,
                    contents: unsealedMessages,
                    onlineOnly: messageSend.message.isOnline,
                    urgent: messageSend.message.isUrgent,
                )
            }
        }
    }

    private func messageSendDidSucceed(
        _ messageSend: OWSMessageSend,
        deviceMessages: [DeviceMessage],
        wasSentByUD: Bool,
    ) async -> [SentDeviceMessage] {
        let message = messageSend.message

        Logger.info("Successfully sent message: \(type(of: message)), serviceId: \(messageSend.serviceId), timestamp: \(message.timestamp), wasSentByUD: \(wasSentByUD)")

        let sentDeviceMessages = deviceMessages.map {
            return SentDeviceMessage(
                destinationDeviceId: $0.deviceId,
                destinationRegistrationId: $0.registrationId,
            )
        }

        await SSKEnvironment.shared.databaseStorageRef.awaitableWrite { transaction in
            deviceMessages.forEach { deviceMessage in
                if let payloadId = messageSend.plaintextPayloadId, let recipientAci = messageSend.serviceId as? Aci {
                    let messageSendLog = SSKEnvironment.shared.messageSendLogRef
                    messageSendLog.recordPendingDelivery(
                        payloadId: payloadId,
                        recipientAci: recipientAci,
                        recipientDeviceId: deviceMessage.deviceId,
                        message: message,
                        tx: transaction,
                    )
                }
            }

            message.updateWithSentRecipients([messageSend.serviceId], wasSentByUD: wasSentByUD, tx: transaction)

            if let resendResponse = message as? OWSOutgoingResendResponse {
                resendResponse.didPerformMessageSend(sentDeviceMessages, to: messageSend.serviceId, tx: transaction)
            }

            SSKEnvironment.shared.profileManagerRef.didSendOrReceiveMessage(
                serviceId: messageSend.serviceId,
                localIdentifiers: messageSend.localIdentifiers,
                tx: transaction,
            )
        }

        return sentDeviceMessages
    }

    private func messageSendDidFail(
        _ messageSend: OWSMessageSend,
        responseError: any Error,
        sealedSenderParameters: SealedSenderParameters?,
    ) async throws -> [SentDeviceMessage] {
        let message = messageSend.message

        Logger.warn("\(type(of: message)) to \(messageSend.serviceId), timestamp: \(message.timestamp), error: \(responseError)")

        switch responseError {
        case SignalError.serviceIdNotFound:
            try await handle404(
                serviceId: messageSend.serviceId,
                localIdentifiers: messageSend.localIdentifiers,
            )
        case SignalError.mismatchedDevices(entries: let entries, message: _):
            let databaseStorage = SSKEnvironment.shared.databaseStorageRef
            await databaseStorage.awaitableWrite { tx in
                handleMismatchedDevices(entries: entries, tx: tx)
            }
            throw responseError
        case SignalError.rateLimitChallengeError(
            token: let token,
            options: let options,
            retryAfter: let retryAfter,
            message: _,
        ):
            // SPAM TODO: Only retry messages with -hasRenderableContent
            Logger.warn("Server requested user complete spam challenge.")
            let spamChallengeResolver = SSKEnvironment.shared.spamChallengeResolverRef
            try await spamChallengeResolver.tryToHandleSilently(
                token: token,
                options: options,
                retryAfter: retryAfter,
            )
            // The resolver has 10s to asynchronously resolve a challenge If it
            // resolves, great! We'll let MessageSender auto-retry. Otherwise, it'll be
            // marked as "pending"
            throw responseError
        default:
            throw responseError
        }
    }

    private func handle404(serviceId: ServiceId, localIdentifiers: LocalIdentifiers) async throws -> Never {
        if !localIdentifiers.contains(serviceId: serviceId) {
            try await checkIfAccountExists(serviceId: serviceId, localIdentifiers: localIdentifiers)
        }
        Logger.warn("Server endpoints disagree about registration status for \(serviceId). Backing off and retrying…")
        throw OWSRetryableMessageSenderError()
    }

    // MARK: - Unregistered, Missing, & Stale Devices

    func handleMismatchedDevices(entries: [MismatchedDeviceEntry], tx: DBWriteTransaction) {
        for entry in entries {
            // Incorrect device set. We should add/remove devices and try again.
            if !entry.missingDevices.isEmpty || !entry.extraDevices.isEmpty {
                _handleMismatchedDevices(
                    serviceId: entry.account,
                    missingDevices: entry.missingDevices.compactMap(DeviceId.init(validating:)),
                    extraDevices: entry.extraDevices.compactMap(DeviceId.init(validating:)),
                    tx: tx,
                )
            }
            // Server reports stale devices. We should reset our session and try again.
            if !entry.staleDevices.isEmpty {
                _handleStaleDevices(
                    serviceId: entry.account,
                    staleDevices: entry.staleDevices.compactMap(DeviceId.init(validating:)),
                    tx: tx,
                )
            }
        }
    }

    private func _handleMismatchedDevices(serviceId: ServiceId, missingDevices: [DeviceId], extraDevices: [DeviceId], tx: DBWriteTransaction) {
        Logger.warn("Mismatched devices for \(serviceId): +\(missingDevices) -\(extraDevices)")
        self.updateDevices(
            serviceId: serviceId,
            devicesToAdd: missingDevices,
            devicesToRemove: extraDevices,
            transaction: tx,
        )
    }

    private func _handleStaleDevices(serviceId: ServiceId, staleDevices: [DeviceId], tx: DBWriteTransaction) {
        Logger.warn("Stale devices for \(serviceId): \(staleDevices)")
        let sessionStore = DependenciesBridge.shared.signalProtocolStoreManager.signalProtocolStore(for: .aci).sessionStore
        for staleDeviceId in staleDevices {
            sessionStore.archiveSession(forServiceId: serviceId, deviceId: staleDeviceId, tx: tx)
        }
    }

    private func updateDevices(
        serviceId: ServiceId,
        deviceIds: [DeviceId],
        tx: DBWriteTransaction,
    ) {
        let recipientFetcher = DependenciesBridge.shared.recipientFetcher
        var recipient = recipientFetcher.fetchOrCreate(serviceId: serviceId, tx: tx)
        self._updateDevices(
            serviceId: serviceId,
            recipient: &recipient,
            devicesToAdd: Array(Set(deviceIds).subtracting(recipient.deviceIds)),
            devicesToRemove: Array(Set(recipient.deviceIds).subtracting(deviceIds)),
            tx: tx,
        )
    }

    func updateDevices(
        serviceId: ServiceId,
        devicesToAdd: [DeviceId],
        devicesToRemove: [DeviceId],
        transaction tx: DBWriteTransaction,
    ) {
        let recipientFetcher = DependenciesBridge.shared.recipientFetcher
        var recipient = recipientFetcher.fetchOrCreate(serviceId: serviceId, tx: tx)
        self._updateDevices(serviceId: serviceId, recipient: &recipient, devicesToAdd: devicesToAdd, devicesToRemove: devicesToRemove, tx: tx)
    }

    private func _updateDevices(
        serviceId: ServiceId,
        recipient: inout SignalRecipient,
        devicesToAdd: [DeviceId],
        devicesToRemove: [DeviceId],
        tx: DBWriteTransaction,
    ) {
        AssertNotOnMainThread()
        owsAssertDebug(Set(devicesToAdd).isDisjoint(with: devicesToRemove))

        let recipientManager = DependenciesBridge.shared.recipientManager
        recipientManager.modifyAndSave(
            &recipient,
            deviceIdsToAdd: devicesToAdd,
            deviceIdsToRemove: devicesToRemove,
            shouldUpdateStorageService: true,
            tx: tx,
        )

        if !devicesToRemove.isEmpty {
            Logger.info("Archiving sessions for extra devices: \(devicesToRemove)")
            let sessionStore = DependenciesBridge.shared.signalProtocolStoreManager.signalProtocolStore(for: .aci).sessionStore
            for deviceId in devicesToRemove {
                sessionStore.archiveSession(forServiceId: serviceId, deviceId: deviceId, tx: tx)
            }
        }
    }

    // MARK: - Encryption

    private func encryptMessage(
        plaintextContent plainText: Data,
        destinationServiceId: ServiceId,
        destinationDeviceId: DeviceId,
        localAci: Aci,
        localDeviceId: DeviceId,
        sealedSenderParameters: SealedSenderParameters?,
        transaction: DBWriteTransaction,
    ) throws -> DeviceMessage {
        owsAssertDebug(!Thread.isMainThread)

        let paddedPlaintext = plainText.paddedMessageBody

        let identityManager = DependenciesBridge.shared.identityManager
        let signalProtocolStoreManager = DependenciesBridge.shared.signalProtocolStoreManager
        let signalProtocolStore = signalProtocolStoreManager.signalProtocolStore(for: .aci)
        let preKeyStore = signalProtocolStoreManager.preKeyStore.forIdentity(.aci)
        let protocolAddress = ProtocolAddress(destinationServiceId, deviceId: destinationDeviceId)
        let localAddress = ProtocolAddress(localAci, deviceId: localDeviceId)

        if let sealedSenderParameters {
            let secretCipher = SMKSecretSessionCipher(
                sessionStore: signalProtocolStore.sessionStore,
                preKeyStore: preKeyStore,
                signedPreKeyStore: preKeyStore,
                kyberPreKeyStore: preKeyStore,
                identityStore: try identityManager.libSignalStore(for: .aci, tx: transaction),
                senderKeyStore: senderKeySendingManager,
            )

            let serializedMessage = try secretCipher.encryptMessage(
                for: protocolAddress,
                localAddress: localAddress,
                paddedPlaintext: paddedPlaintext,
                contentHint: sealedSenderParameters.contentHint.signalClientHint,
                groupId: sealedSenderParameters.envelopeGroupId(tx: transaction),
                senderCertificate: sealedSenderParameters.senderCertificate,
                protocolContext: transaction,
            )

            // We had better have a session after encrypting for this recipient!
            let session = try signalProtocolStore.sessionStore.loadSession(
                for: protocolAddress,
                context: transaction,
            )!

            return .sealedSender(SingleOutboundSealedSenderMessage(
                deviceId: destinationDeviceId,
                registrationId: try session.remoteRegistrationId(),
                contents: serializedMessage,
            ))

        } else {
            let result = try signalEncrypt(
                message: paddedPlaintext,
                for: protocolAddress,
                localAddress: localAddress,
                sessionStore: signalProtocolStore.sessionStore,
                identityStore: identityManager.libSignalStore(for: .aci, tx: transaction),
                context: transaction,
            )

            // We had better have a session after encrypting for this recipient!
            let session = try signalProtocolStore.sessionStore.loadSession(
                for: protocolAddress,
                context: transaction,
            )!

            return .unsealed(SingleOutboundUnsealedMessage(
                deviceId: destinationDeviceId,
                registrationId: try session.remoteRegistrationId(),
                contents: result,
            ))
        }
    }

    private func wrapPlaintextMessage(
        plaintextContent rawPlaintext: Data,
        serviceId: ServiceId,
        deviceId: DeviceId,
        sealedSenderParameters: SealedSenderParameters?,
        transaction: DBWriteTransaction,
    ) throws -> DeviceMessage {
        owsAssertDebug(!Thread.isMainThread)

        let identityManager = DependenciesBridge.shared.identityManager
        let protocolAddress = ProtocolAddress(serviceId, deviceId: deviceId)

        let plaintext = try PlaintextContent(bytes: rawPlaintext)

        if let sealedSenderParameters {
            let usmc = try UnidentifiedSenderMessageContent(
                CiphertextMessage(plaintext),
                from: sealedSenderParameters.senderCertificate,
                contentHint: sealedSenderParameters.contentHint.signalClientHint,
                groupId: sealedSenderParameters.envelopeGroupId(tx: transaction) ?? Data(),
            )
            let outerBytes = try sealedSenderEncrypt(
                usmc,
                for: protocolAddress,
                identityStore: identityManager.libSignalStore(for: .aci, tx: transaction),
                context: transaction,
            )

            guard let session = try validSession(for: serviceId, deviceId: deviceId, tx: transaction) else {
                throw SignalError.sessionNotFound("")
            }

            return .sealedSender(SingleOutboundSealedSenderMessage(
                deviceId: deviceId,
                registrationId: try session.remoteRegistrationId(),
                contents: outerBytes,
            ))
        } else {
            guard let session = try validSession(for: serviceId, deviceId: deviceId, tx: transaction) else {
                throw SignalError.sessionNotFound("")
            }
            return .unsealed(SingleOutboundUnsealedMessage(
                deviceId: deviceId,
                registrationId: try session.remoteRegistrationId(),
                contents: CiphertextMessage(plaintext),
            ))
        }
    }
}
