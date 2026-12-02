//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

#if TESTABLE_BUILD

class MockPreKeyManager: PreKeyManager {
    func isAppLockedDueToPreKeyUpdateFailures(registeredState: RegisteredState, tx: SignalServiceKit.DBReadTransaction) -> Bool { false }
    func refreshOneTimePreKeysCheckDidSucceed() { }
    func resetOneTimePreKeyCheckTimestamp() { }
    func checkPreKeysIfNecessary() async throws { }
    var attemptedRefreshes: [(OWSIdentity, Bool)] = []

    func createPreKeysForRegistration(signedBy keyPair: IdentityKeyPair) -> RegistrationPreKeyBundle {
        return RegistrationPreKeyBundle(
            identityKey: keyPair,
            signedPreKey: SignedPreKeyStoreImpl.generateSignedPreKey(keyId: PreKeyId.random(), signedBy: keyPair.privateKey),
            lastResortPreKey: generateLastResortKyberPreKey(signedBy: keyPair.privateKey),
        )
    }

    var didFinalizeRegistrationPrekeys = false

    func finalizePreKeysFromRegistration(
        forIdentity identity: OWSIdentity,
        ecSignedPreKey: SignedPreKeyRecord,
        kemLastResortPreKey: KyberPreKeyRecord,
        tx: DBWriteTransaction,
    ) {
        didFinalizeRegistrationPrekeys = true
    }

    func rotateSignedPreKeysIfNeeded() async throws {}

    func refreshOneTimePreKeys(forIdentity identity: OWSIdentity, alsoRefreshSignedPreKey shouldRefreshSignedPreKey: Bool) async throws {
        attemptedRefreshes.append((identity, shouldRefreshSignedPreKey))
    }

    func generateLastResortKyberPreKey(signedBy identityKey: PrivateKey) -> LibSignalClient.KyberPreKeyRecord {
        return KyberPreKeyStoreImpl.generatePreKeyRecord(keyId: PreKeyId.random(), now: Date(), signedBy: identityKey)
    }

    func cullPreKeys() async throws(CancellationError) {
    }

    func setIsChangingNumber(_ isChangingNumber: Bool) {
    }
}

#endif
