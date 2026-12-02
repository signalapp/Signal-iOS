//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

public struct RegistrationPreKeyUploadBundle {
    public let identity: OWSIdentity
    public let identityKeyPair: LibSignalClient.IdentityKeyPair
    public let signedPreKey: LibSignalClient.SignedPreKeyRecord
    public let lastResortPreKey: LibSignalClient.KyberPreKeyRecord

    public init(
        identity: OWSIdentity,
        identityKeyPair: LibSignalClient.IdentityKeyPair,
        signedPreKey: LibSignalClient.SignedPreKeyRecord,
        lastResortPreKey: LibSignalClient.KyberPreKeyRecord,
    ) {
        self.identity = identity
        self.identityKeyPair = identityKeyPair
        self.signedPreKey = signedPreKey
        self.lastResortPreKey = lastResortPreKey
    }
}
