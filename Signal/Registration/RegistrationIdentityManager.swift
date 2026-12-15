//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import SignalServiceKit

struct RegistrationIdentityManager {
    private let identityManager: any OWSIdentityManager
    private let preKeyManager: any PreKeyManager
    private let tsAccountManager: any TSAccountManager

    init(
        identityManager: any OWSIdentityManager,
        preKeyManager: any PreKeyManager,
        tsAccountManager: any TSAccountManager,
    ) {
        self.identityManager = identityManager
        self.preKeyManager = preKeyManager
        self.tsAccountManager = tsAccountManager
    }

    func generateIdentity(signedBy keyPair: IdentityKeyPair, now: Date = Date()) -> RegistrationIdentity {
        let identityKey = keyPair.privateKey
        return RegistrationIdentity(
            registrationId: RegistrationIdGenerator.generate(),
            preKeyBundle: RegistrationPreKeyBundle(
                identityKey: keyPair,
                signedPreKey: SignedPreKeyStoreImpl.generateSignedPreKey(
                    keyId: PreKeyId.random(),
                    signedBy: identityKey,
                ),
                lastResortPreKey: KyberPreKeyStoreImpl.generatePreKeyRecord(
                    keyId: PreKeyId.random(),
                    now: now,
                    signedBy: identityKey,
                ),
            ),
        )
    }

    func saveGeneratedIdentity(
        _ generatedIdentity: RegistrationIdentity?,
        forIdentity identity: OWSIdentity,
        tx: DBWriteTransaction,
    ) {
        // If we're going to clear the identity key (e.g., the PNI identity key for
        // a numberless account), don't clear it until the end of registration.
        // (Unlike registration IDs and pre keys, we maintain identity keys where
        // possible to avoid spurious Safety Number changes.)
        identityManager.setIdentityKeyPair(generatedIdentity?.preKeyBundle.identityKey, for: identity, tx: tx)
        guard let generatedIdentity else {
            // Other identity state is cleared before the registration attempt, so do
            // nothing if it shouldn't exist (because it already doesn't).
            return
        }
        tsAccountManager.setRegistrationId(generatedIdentity.registrationId, for: identity, tx: tx)
        preKeyManager.finalizePreKeysFromRegistration(
            forIdentity: identity,
            ecSignedPreKey: generatedIdentity.preKeyBundle.signedPreKey,
            kemLastResortPreKey: generatedIdentity.preKeyBundle.lastResortPreKey,
            tx: tx,
        )
    }
}
