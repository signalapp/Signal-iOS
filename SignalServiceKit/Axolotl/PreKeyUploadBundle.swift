//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

public struct RegistrationPreKeyBundle {
    public let identityKey: LibSignalClient.IdentityKeyPair
    public let signedPreKey: LibSignalClient.SignedPreKeyRecord
    public let lastResortPreKey: LibSignalClient.KyberPreKeyRecord

    public init(
        identityKey: LibSignalClient.IdentityKeyPair,
        signedPreKey: LibSignalClient.SignedPreKeyRecord,
        lastResortPreKey: LibSignalClient.KyberPreKeyRecord,
    ) {
        self.identityKey = identityKey
        self.signedPreKey = signedPreKey
        self.lastResortPreKey = lastResortPreKey
    }
}
