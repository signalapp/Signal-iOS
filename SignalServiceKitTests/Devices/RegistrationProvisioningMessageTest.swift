//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import Testing

@testable import SignalServiceKit

struct RegistrationProvisioningMessageTest {
    private func makeProto() -> RegistrationProtos_RegistrationProvisionMessage {
        let aciIdentityKeyPair = IdentityKeyPair.generate()
        let pniIdentityKeyPair = IdentityKeyPair.generate()

        var proto = RegistrationProtos_RegistrationProvisionMessage()
        proto.aci = Aci.randomForTesting().serviceIdBinary
        proto.accountEntropyPool = AccountEntropyPool().rawString
        proto.e164 = "+17875550100"
        proto.platform = .ios
        proto.aciIdentityKeyPublic = aciIdentityKeyPair.publicKey.serialize()
        proto.aciIdentityKeyPrivate = aciIdentityKeyPair.privateKey.serialize()
        proto.pniIdentityKeyPublic = pniIdentityKeyPair.publicKey.serialize()
        proto.pniIdentityKeyPrivate = pniIdentityKeyPair.privateKey.serialize()
        return proto
    }

    @Test
    func testNoBackup() throws {
        let message = try RegistrationProvisioningMessage(makeProto())

        #expect(message.tier == nil)
        #expect(message.backupTimestamp == nil)
        #expect(message.backupSizeBytes == nil)
    }

    @Test(arguments: [.free, .paid] as [RegistrationProvisioningMessage.BackupTier])
    func testBackup(tier: RegistrationProvisioningMessage.BackupTier) throws {
        var proto = makeProto()
        switch tier {
        case .free: proto.tier = .free
        case .paid: proto.tier = .paid
        }
        proto.backupTimestampMs = 1_700_000_000_000
        proto.backupSizeBytes = 1234

        let message = try RegistrationProvisioningMessage(proto)

        #expect(message.tier == tier)
        #expect(message.backupTimestamp == 1_700_000_000_000)
        #expect(message.backupSizeBytes == 1234)
    }
}
