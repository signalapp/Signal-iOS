//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import Testing
@testable import SignalServiceKit

struct IdentityKeyPairTest {
    @Test
    func testInvalidPublicSerialization() throws {
        let keyPair = IdentityKeyPair.generate()
        let publicKeyData = keyPair.publicKey.keyBytes
        let publicKey = try PublicKey(keyData: publicKeyData)
        #expect(publicKey == keyPair.publicKey)
        #expect(throws: Error.self) {
            try PublicKey(keyData: publicKeyData.dropFirst())
        }
        #expect(throws: Error.self) {
            try PublicKey(keyData: publicKeyData + [0x41])
        }
    }
}
