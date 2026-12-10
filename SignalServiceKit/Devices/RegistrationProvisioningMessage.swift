//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

public struct RegistrationProvisioningMessage {

    public enum Capability: String {
        case wifiaware = "wifiaware"
    }

    /// Wraps state that's only available for accounts with phone numbers.
    public struct PhoneNumberState {
        public let phoneNumber: E164
        public let pniIdentityKeyPair: IdentityKeyPair

        public init(phoneNumber: E164, pniIdentityKeyPair: IdentityKeyPair) {
            self.phoneNumber = phoneNumber
            self.pniIdentityKeyPair = pniIdentityKeyPair
        }
    }

    public enum AccountType {
        case phoneNumberfull(PhoneNumberState)
        case phoneNumberless
    }

    public enum Platform {
        case ios
        case android
    }

    public enum BackupTier: Equatable, Sendable {
        case free
        case paid
    }

    public let aci: Aci
    public let aciIdentityKeyPair: IdentityKeyPair
    public let accountEntropyPool: AccountEntropyPool
    public let accountType: AccountType
    public let pin: String?
    public let platform: Platform
    public let tier: BackupTier?
    public let backupVersion: UInt64?
    public let backupTimestamp: UInt64?
    public let backupSizeBytes: UInt64?
    public let restoreMethodToken: String?
    public let lastBackupForwardSecrecyToken: LibSignalClient.BackupForwardSecrecyToken?
    public let nextBackupSecretData: BackupNonce.NextSecretMetadata?
    public let capabilites: [Capability]

    public init(
        aci: Aci,
        aciIdentityKeyPair: IdentityKeyPair,
        accountEntropyPool: AccountEntropyPool,
        accountType: AccountType,
        pin: String?,
        tier: BackupTier?,
        backupVersion: UInt64?,
        backupTimestamp: UInt64?,
        backupSizeBytes: UInt64?,
        restoreMethodToken: String?,
        lastBackupForwardSecrecyToken: LibSignalClient.BackupForwardSecrecyToken?,
        nextBackupSecretData: BackupNonce.NextSecretMetadata?,
        capabilites: [Capability],
    ) {
        self.platform = .ios
        self.aci = aci
        self.aciIdentityKeyPair = aciIdentityKeyPair
        self.accountEntropyPool = accountEntropyPool
        self.accountType = accountType
        self.pin = pin
        self.tier = tier
        self.backupVersion = backupVersion
        self.backupTimestamp = backupTimestamp
        self.backupSizeBytes = backupSizeBytes
        self.restoreMethodToken = restoreMethodToken
        self.lastBackupForwardSecrecyToken = lastBackupForwardSecrecyToken
        self.nextBackupSecretData = nextBackupSecretData
        self.capabilites = capabilites
    }

    public init(_ proto: RegistrationProtos_RegistrationProvisionMessage) throws {
        self.aciIdentityKeyPair = try IdentityKeyPair(
            publicKey: PublicKey(proto.aciIdentityKeyPublic),
            privateKey: PrivateKey(proto.aciIdentityKeyPrivate),
        )

        self.accountEntropyPool = try AccountEntropyPool(key: proto.accountEntropyPool)

        self.aci = try Aci.parseFrom(serviceIdBinary: proto.aci)

        let accountType: AccountType
        if proto.hasE164 {
            guard let phoneNumber = E164(proto.e164) else {
                throw OWSGenericError("missing number from provisioning message")
            }
            let pniIdentityKeyPair = try IdentityKeyPair(
                publicKey: PublicKey(proto.pniIdentityKeyPublic),
                privateKey: PrivateKey(proto.pniIdentityKeyPrivate),
            )
            accountType = .phoneNumberfull(PhoneNumberState(
                phoneNumber: phoneNumber,
                pniIdentityKeyPair: pniIdentityKeyPair,
            ))
        } else {
            guard BuildFlags.phoneNumberlessCanReceiveQuickRestoreMessage else {
                throw OWSGenericError("can't quick restore #less account")
            }
            accountType = .phoneNumberless
        }
        self.accountType = accountType

        self.pin = proto.pin

        self.platform = proto.platform == .android ? .android : .ios

        if proto.hasTier {
            self.tier = proto.tier == .paid ? .paid : .free
        } else {
            self.tier = nil
        }
        self.backupVersion = proto.backupVersion
        self.backupTimestamp = proto.backupTimestampMs == 0 ? nil : proto.backupTimestampMs
        self.backupSizeBytes = proto.backupSizeBytes == 0 ? nil : proto.backupSizeBytes

        self.restoreMethodToken = proto.restoreMethodToken

        self.capabilites = proto.capabilities.compactMap { Capability(rawValue: $0) }

        if let data = proto.lastBackupForwardSecrecyToken.nilIfEmpty {
            self.lastBackupForwardSecrecyToken = try LibSignalClient.BackupForwardSecrecyToken(contents: data)
        } else {
            self.lastBackupForwardSecrecyToken = nil
        }

        if let data = proto.nextBackupSecretData.nilIfEmpty {
            self.nextBackupSecretData = BackupNonce.NextSecretMetadata(data: data)
        } else {
            self.nextBackupSecretData = nil
        }
    }

    /// - Parameter theirPublicKey: The secondary's public key from its provisioning QR code.
    /// - Returns: A serialized `ProvisionEnvelope`.
    public func buildEncryptedMessageBody(theirPublicKey: ProvisioningPublicKey) throws -> Data {
        var messageBuilder = RegistrationProtos_RegistrationProvisionMessage()

        messageBuilder.accountEntropyPool = accountEntropyPool.rawString
        messageBuilder.aci = aci.serviceIdBinary
        if let pin {
            messageBuilder.pin = pin
        }

        messageBuilder.aciIdentityKeyPublic = aciIdentityKeyPair.publicKey.serialize()
        messageBuilder.aciIdentityKeyPrivate = aciIdentityKeyPair.privateKey.serialize()

        switch accountType {
        case .phoneNumberfull(let phoneNumberState):
            messageBuilder.e164 = phoneNumberState.phoneNumber.stringValue
            messageBuilder.pniIdentityKeyPublic = phoneNumberState.pniIdentityKeyPair.publicKey.serialize()
            messageBuilder.pniIdentityKeyPrivate = phoneNumberState.pniIdentityKeyPair.privateKey.serialize()
        case .phoneNumberless:
            break
        }

        messageBuilder.platform = .ios

        // TODO: [Backups] Check backups are enabled before populating this
        if let tier {
            let protoTier: RegistrationProtos_RegistrationProvisionMessage.Tier
            switch tier {
            case .free: protoTier = .free
            case .paid: protoTier = .paid
            }
            messageBuilder.tier = protoTier
        }

        if let backupVersion {
            messageBuilder.backupVersion = backupVersion
        }

        if let backupTimestamp {
            messageBuilder.backupTimestampMs = backupTimestamp
        }
        if let backupSizeBytes {
            messageBuilder.backupSizeBytes = backupSizeBytes
        }

        if let restoreMethodToken {
            messageBuilder.restoreMethodToken = restoreMethodToken
        }

        if let lastBackupForwardSecrecyToken {
            messageBuilder.lastBackupForwardSecrecyToken = lastBackupForwardSecrecyToken.serialize()
        }
        if let nextBackupSecretData {
            messageBuilder.nextBackupSecretData = nextBackupSecretData.data
        }

        messageBuilder.capabilities = capabilites.map { $0.rawValue }

        let plainTextMessage = try messageBuilder.serializedData()

        do {
            return try encryptProvisionMessage(
                secondaryPublicKey: theirPublicKey,
                provisionMessage: plainTextMessage,
            )
        } catch {
            throw OWSAssertionError("Failed to encrypt registration provisioning message")
        }
    }
}
