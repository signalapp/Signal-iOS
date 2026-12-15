//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

public protocol PreKeyManager {
    func isAppLockedDueToPreKeyUpdateFailures(registeredState: RegisteredState, tx: DBReadTransaction) -> Bool

    func resetOneTimePreKeyCheckTimestamp()

    func checkPreKeysIfNecessary() async throws

    /// Finalizes pre keys from registration. Must be called to save the pre
    /// keys to the database. Shouldn't be called for the `.pni` identity unless
    /// the account has a phone number.
    func finalizePreKeysFromRegistration(
        forIdentity identity: OWSIdentity,
        ecSignedPreKey: LibSignalClient.SignedPreKeyRecord,
        kemLastResortPreKey: LibSignalClient.KyberPreKeyRecord,
        tx: DBWriteTransaction,
    )

    func rotateSignedPreKeysIfNeeded() async throws

    func refreshOneTimePreKeys(
        forIdentity identity: OWSIdentity,
        alsoRefreshSignedPreKey shouldRefreshSignedPreKey: Bool,
    ) async throws

    func setIsChangingNumber(_ isChangingNumber: Bool)

    func cullPreKeys() async throws(CancellationError)
}
