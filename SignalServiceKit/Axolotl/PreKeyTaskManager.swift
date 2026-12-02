//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient

/// Used by ``PreKeyManagerImpl`` to actually execute prekey tasks.
/// Stateless! All state exists within each task function. The only instance vars are dependencies.
///
/// A PreKey task is broken down into the following steps:
/// 1. Fetch the identity key.  If this is a create operation, create the key, otherwise error if missing
/// 2. If registered and not a create operation, check that message processing is idle before continuing
/// 3. Check the server for the number of remaining PreKeys (skip on create/force refresh)
/// 4. Run any logic to determine what requested operations are really necessary
/// 5. Generate the necessary keys for the resulting operations
/// 6. Upload these new keys to the server (except for registration/provisioning)
/// 7. Store the new keys and run any cleanup logic
struct PreKeyTaskManager {
    private let logger = PrefixedLogger(prefix: "[PreKey]")

    private let dateProvider: DateProvider
    private let db: any DB
    private let identityKeyMismatchManager: IdentityKeyMismatchManager
    private let identityManager: OWSIdentityManager
    private let messageWaiter: any MessageWaiter
    private let protocolStoreManager: SignalProtocolStoreManager
    private let remoteConfigProvider: any RemoteConfigProvider
    private let serviceProvider: any ServiceProvider

    init(
        dateProvider: @escaping DateProvider,
        db: any DB,
        identityKeyMismatchManager: IdentityKeyMismatchManager,
        identityManager: OWSIdentityManager,
        messageWaiter: any MessageWaiter,
        protocolStoreManager: SignalProtocolStoreManager,
        remoteConfigProvider: any RemoteConfigProvider,
        serviceProvider: any ServiceProvider,
    ) {
        self.dateProvider = dateProvider
        self.db = db
        self.identityKeyMismatchManager = identityKeyMismatchManager
        self.identityManager = identityManager
        self.messageWaiter = messageWaiter
        self.protocolStoreManager = protocolStoreManager
        self.remoteConfigProvider = remoteConfigProvider
        self.serviceProvider = serviceProvider
    }

    enum Constants {
        // We generate 100 one-time prekeys at a time.
        // Replenish whenever 10 or less remain
        static let EphemeralPreKeysMinimumCount: UInt = 10

        static let PqPreKeysMinimumCount: UInt = 10

        // Signed prekeys should be rotated every at least every 2 days
        static let SignedPreKeyRotationTime: TimeInterval = 2 * .day

        static let LastResortPqPreKeyRotationTime: TimeInterval = 2 * .day
    }

    enum Error: Swift.Error {
        case noIdentityKey
    }

    // MARK: - API

    // MARK: Registration/Provisioning

    /// When we register, we create a new identity key and other keys. So this variant:
    /// CAN create a new identity key (or uses any existing one)
    /// ALWAYS changes the targeted keys (regardless of current key state)
    func createForRegistration(forIdentity identity: OWSIdentity) async -> RegistrationPreKeyUploadBundle {
        logger.info("create for registration")
        let protocolStore = self.protocolStoreManager.signalProtocolStore(for: identity)
        return await db.awaitableWrite { tx in
            let bundle = self.generateKeysForRegistration(forIdentity: identity, tx: tx)
            protocolStore.signedPreKeyStore.storeSignedPreKey(bundle.signedPreKey, tx: tx)
            protocolStore.kyberPreKeyStore.storePreKeyRecords([bundle.lastResortPreKey], isLastResort: true, tx: tx)
            return bundle
        }
    }

    /// When we provision, we use the primary's identity key to create other keys. So this variant:
    /// NEVER creates an identity key
    /// ALWAYS changes the targeted keys (regardless of current key state)
    func createForProvisioning(forIdentity identity: OWSIdentity, keyPair: IdentityKeyPair) async -> RegistrationPreKeyUploadBundle {
        logger.info("create for provisioning")
        let protocolStore = self.protocolStoreManager.signalProtocolStore(for: identity)
        return await db.awaitableWrite { tx in
            let bundle = generateKeysForProvisioning(forIdentity: identity, keyPair: keyPair, tx: tx)
            protocolStore.signedPreKeyStore.storeSignedPreKey(bundle.signedPreKey, tx: tx)
            protocolStore.kyberPreKeyStore.storePreKeyRecords([bundle.lastResortPreKey], isLastResort: true, tx: tx)
            return bundle
        }
    }

    func persistRegistrationBundle(_ bundle: RegistrationPreKeyUploadBundle) async {
        logger.info("persist after registration/provisioning")
        let protocolStore = self.protocolStoreManager.signalProtocolStore(for: bundle.identity)
        await db.awaitableWrite { tx in
            protocolStore.signedPreKeyStore.setLastSuccessfulRotationDate(self.dateProvider(), tx: tx)
            protocolStore.signedPreKeyStore.setReplacedAtToNowIfNil(exceptFor: bundle.signedPreKey.id, tx: tx)
            protocolStore.kyberPreKeyStore.setLastSuccessfulRotationDate(self.dateProvider(), tx: tx)
            protocolStore.kyberPreKeyStore.setReplacedAtToNowIfNil(exceptFor: [bundle.lastResortPreKey.id], isLastResort: true, tx: tx)
        }
    }

    private func shouldRotateSignedPreKey(forIdentity identity: OWSIdentity) -> Bool {
        let protocolStore = self.protocolStoreManager.signalProtocolStore(for: identity)
        let lastSuccessfulRotation = db.read { tx in
            return protocolStore.signedPreKeyStore.getLastSuccessfulRotationDate(tx: tx)
        }
        let preKeyAge = dateProvider().timeIntervalSince(lastSuccessfulRotation ?? .distantPast)
        return preKeyAge >= Constants.SignedPreKeyRotationTime
    }

    private func shouldRotateLastResortPqPreKey(forIdentity identity: OWSIdentity) -> Bool {
        let protocolStore = self.protocolStoreManager.signalProtocolStore(for: identity)
        let lastSuccessfulRotation = db.read { tx in
            return protocolStore.kyberPreKeyStore.getLastSuccessfulRotationDate(tx: tx)
        }
        let preKeyAge = dateProvider().timeIntervalSince(lastSuccessfulRotation ?? .distantPast)
        return preKeyAge >= Constants.LastResortPqPreKeyRotationTime
    }

    // MARK: Standard Operations

    /// When we create refresh keys (happens periodically) we should never change
    /// our identity key, but may rotate other keys depending on expiration. So this variant:
    /// CANNOT create a new identity key
    /// SOMETIMES changes the targeted keys (dependent on current key state)
    /// In other words, this variant can potentially no-op.
    func refresh(
        identity: OWSIdentity,
        targets: PreKeyTargets,
        force: Bool = false,
    ) async throws {
        do {
            try await _refresh(identity: identity, targets: targets, force: force)
        } catch {
            switch error {
            case is SignalError:
                // We think we might have an incorrect identity key -- check it and
                // deregister if it's wrong. We always eat this error because we want the
                // caller to see the `error` from `_refresh`.
                try? await identityKeyMismatchManager.validateIdentityKey(for: identity)
            default:
                break
            }
            throw error
        }
    }

    private func _refresh(
        identity: OWSIdentity,
        targets: PreKeyTargets,
        force: Bool,
    ) async throws {
        let protocolStore = self.protocolStoreManager.signalProtocolStore(for: identity)

        try await waitForMessageProcessing(identity: identity)

        if targets.contains(target: .signedPreKey), force || shouldRotateSignedPreKey(forIdentity: identity) {
            logger.info("[\(identity)] refreshing signedEcPreKey")
            let preKey = try await db.awaitableWrite { tx in
                let identityKey = try self.requireIdentityKeyPair(for: identity, tx: tx)
                let preKeyId = protocolStore.signedPreKeyStore.allocatePreKeyId(tx: tx)
                let preKey = SignedPreKeyStoreImpl.generateSignedPreKey(
                    keyId: preKeyId,
                    signedBy: identityKey.keyPair.privateKey,
                )
                protocolStore.signedPreKeyStore.storeSignedPreKey(preKey, tx: tx)
                return preKey
            }
            let publicPreKey = try PublicSignedEcPreKey(preKey)
            try await serviceProvider.withAuthService(.keys) {
                try await $0.setSignedEcPreKey(identity: identity.serviceIdKind, preKey: publicPreKey)
            }
            await db.awaitableWrite { tx in
                protocolStore.signedPreKeyStore.setLastSuccessfulRotationDate(self.dateProvider(), tx: tx)
                protocolStore.signedPreKeyStore.setReplacedAtToNowIfNil(exceptFor: preKey.id, tx: tx)
            }
        }

        if targets.contains(target: .lastResortPqPreKey), force || shouldRotateLastResortPqPreKey(forIdentity: identity) {
            logger.info("[\(identity)] refreshing lastResortKemPreKey")
            let preKey = try await db.awaitableWrite { tx in
                let identityKey = try self.requireIdentityKeyPair(for: identity, tx: tx)
                let preKeyIds = protocolStore.kyberPreKeyStore.allocatePreKeyIds(count: 1, tx: tx)
                let preKey = protocolStore.kyberPreKeyStore.generatePreKeyRecords(
                    forPreKeyIds: preKeyIds,
                    signedBy: identityKey.keyPair.privateKey,
                ).first!
                protocolStore.kyberPreKeyStore.storePreKeyRecords([preKey], isLastResort: true, tx: tx)
                return preKey
            }
            let publicPreKey = try PublicKemPreKey(preKey)
            try await serviceProvider.withAuthService(.keys) {
                try await $0.setLastResortKemPreKey(identity: identity.serviceIdKind, preKey: publicPreKey)
            }
            await db.awaitableWrite { tx in
                protocolStore.kyberPreKeyStore.setLastSuccessfulRotationDate(self.dateProvider(), tx: tx)
                protocolStore.kyberPreKeyStore.setReplacedAtToNowIfNil(exceptFor: [preKey.id], isLastResort: true, tx: tx)
            }
        }

        guard targets.contains(target: .oneTimePreKey) || targets.contains(target: .oneTimePqPreKey) else {
            // Don't `getPreKeyCount` unless we're planning to use it.
            return
        }

        let oneTimeEcPreKeyCount: UInt32
        let oneTimeKemPreKeyCount: UInt32

        if force {
            oneTimeEcPreKeyCount = 0
            oneTimeKemPreKeyCount = 0
        } else {
            let preKeyCounts = try await serviceProvider.withAuthService(.keys) {
                return try await $0.getPreKeyCount()
            }
            switch identity {
            case .aci:
                oneTimeEcPreKeyCount = preKeyCounts.aciEcPreKeyCount
                oneTimeKemPreKeyCount = preKeyCounts.aciKemPreKeyCount
            case .pni:
                oneTimeEcPreKeyCount = preKeyCounts.pniEcPreKeyCount
                oneTimeKemPreKeyCount = preKeyCounts.pniKemPreKeyCount
            }
        }

        if targets.contains(target: .oneTimePreKey), oneTimeEcPreKeyCount < Constants.EphemeralPreKeysMinimumCount {
            logger.info("[\(identity)] refreshing oneTimeEcPreKeys")
            let preKeys = await db.awaitableWrite { tx in
                let preKeyIds = protocolStore.preKeyStore.allocatePreKeyIds(tx: tx)
                let preKeys = PreKeyStoreImpl.generatePreKeyRecords(forPreKeyIds: preKeyIds)
                protocolStore.preKeyStore.storePreKeyRecords(preKeys, tx: tx)
                return preKeys
            }
            let publicPreKeys = try preKeys.map { try PublicEcPreKey($0) }
            try await serviceProvider.withAuthService(.keys) {
                try await $0.setOneTimeEcPreKeys(identity: identity.serviceIdKind, preKeys: publicPreKeys)
            }
            await db.awaitableWrite { tx in
                protocolStore.preKeyStore.setReplacedAtToNowIfNil(exceptFor: preKeys.map(\.id), tx: tx)
            }
        }

        if targets.contains(target: .oneTimePqPreKey), oneTimeKemPreKeyCount < Constants.PqPreKeysMinimumCount {
            logger.info("[\(identity)] refreshing oneTimeKemPreKeys")
            let preKeys = try await db.awaitableWrite { tx in
                let identityKey = try self.requireIdentityKeyPair(for: identity, tx: tx)
                let preKeyIds = protocolStore.kyberPreKeyStore.allocatePreKeyIds(count: 100, tx: tx)
                let preKeys = protocolStore.kyberPreKeyStore.generatePreKeyRecords(
                    forPreKeyIds: preKeyIds,
                    signedBy: identityKey.keyPair.privateKey,
                )
                protocolStore.kyberPreKeyStore.storePreKeyRecords(preKeys, isLastResort: false, tx: tx)
                return preKeys
            }
            let publicPreKeys = try preKeys.map { try PublicKemPreKey($0) }
            try await serviceProvider.withAuthService(.keys) {
                try await $0.setOneTimeKemPreKeys(identity: identity.serviceIdKind, preKeys: publicPreKeys)
            }
            await db.awaitableWrite { tx in
                protocolStore.kyberPreKeyStore.setReplacedAtToNowIfNil(exceptFor: preKeys.map(\.id), isLastResort: false, tx: tx)
            }
        }
    }

    // MARK: - Private helpers

    // MARK: Per-identity registration generators

    private func generateKeysForRegistration(
        forIdentity identity: OWSIdentity,
        tx: DBWriteTransaction,
    ) -> RegistrationPreKeyUploadBundle {
        return generateKeysForProvisioning(
            forIdentity: identity,
            keyPair: getOrCreateIdentityKeyPair(identity: identity, tx: tx).identityKeyPair,
            tx: tx,
        )
    }

    private func generateKeysForProvisioning(
        forIdentity identity: OWSIdentity,
        keyPair: IdentityKeyPair,
        tx: DBWriteTransaction,
    ) -> RegistrationPreKeyUploadBundle {
        let identityKey = keyPair.privateKey
        let protocolStore = self.protocolStoreManager.signalProtocolStore(for: identity)

        let signedPreKeyStore = protocolStore.signedPreKeyStore
        let signedPreKey = SignedPreKeyStoreImpl.generateSignedPreKey(
            keyId: signedPreKeyStore.allocatePreKeyId(tx: tx),
            signedBy: identityKey,
        )

        let kyberPreKeyStore = protocolStore.kyberPreKeyStore
        let lastResortPreKey = kyberPreKeyStore.generatePreKeyRecords(
            forPreKeyIds: kyberPreKeyStore.allocatePreKeyIds(count: 1, tx: tx),
            signedBy: identityKey,
        ).first!

        return RegistrationPreKeyUploadBundle(
            identity: identity,
            identityKeyPair: keyPair,
            signedPreKey: signedPreKey,
            lastResortPreKey: lastResortPreKey,
        )
    }

    // MARK: Identity Key

    private func getOrCreateIdentityKeyPair(
        identity: OWSIdentity,
        tx: DBWriteTransaction,
    ) -> ECKeyPair {
        let existingKeyPair = identityManager.identityKeyPair(for: identity, tx: tx)
        if let identityKeyPair = existingKeyPair {
            return identityKeyPair
        }
        let identityKeyPair = identityManager.generateNewIdentityKeyPair()
        identityManager.setIdentityKeyPair(
            identityKeyPair,
            for: identity,
            tx: tx,
        )
        return identityKeyPair
    }

    func requireIdentityKeyPair(
        for identity: OWSIdentity,
        tx: DBReadTransaction,
    ) throws -> ECKeyPair {
        guard let identityKey = identityManager.identityKeyPair(for: identity, tx: tx) else {
            logger.warn("cannot perform operation for \(identity); missing identity key")
            throw Error.noIdentityKey
        }
        return identityKey
    }

    // MARK: Message Processing

    /// Waits (potentially forever) for message processing. Supports cancellation.
    private func waitForMessageProcessing(identity: OWSIdentity) async throws(CancellationError) {
        switch identity {
        case .aci:
            // We can't change our ACI via a message, so there's no need to wait.
            return
        case .pni:
            // Our PNI might change via a change number message, so wait.
            break
        }

        try await messageWaiter.waitForFetchingAndProcessing()
    }

    // MARK: Culling

    /// The "grace period" to use when culling pre keys before we've finished
    /// processing messages. After we rotate pre keys, there might still be
    /// not-yet-received messages that we're about to receive that reference
    /// obsolete pre keys. We defer culling pre keys in this "grace period"
    /// until `cullStateAfterMessageProcessing` (which is typically called in
    /// quick succession but may take longer in pathological cases).
    private func gracePeriodBeforeMessageProcessing() -> TimeInterval {
        let messageQueueTime = remoteConfigProvider.currentConfig().messageQueueTime
        owsAssertDebug(.day <= messageQueueTime && messageQueueTime <= 90 * .day)
        return messageQueueTime.clamp(.day, 90 * .day)
    }

    func cullPreKeys() async throws(CancellationError) {
        let preKeyStore = protocolStoreManager.preKeyStore

        await db.awaitableWrite { tx in
            preKeyStore.cullPreKeys(now: dateProvider(), gracePeriod: gracePeriodBeforeMessageProcessing(), tx: tx)
        }
        try await messageWaiter.waitForFetchingAndProcessing()
        await db.awaitableWrite { tx in
            preKeyStore.cullPreKeys(now: dateProvider(), gracePeriod: 0, tx: tx)
        }
    }
}
