//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

private let lastPreKeyRotationDate = "lastKeyRotationDate"

public class SignedPreKeyStoreImpl {
    private let identity: OWSIdentity
    private let metadataStore: KeyValueStore
    private let preKeyStore: PreKeyStore

    private enum Constants {
        static let lastKeyId = "TSStorageInternalSettingsNextPreKeyId"
    }

    init(for identity: OWSIdentity, preKeyStore: PreKeyStore) {
        self.identity = identity
        self.metadataStore = KeyValueStore(
            collection: {
                switch identity {
                case .aci: "TSStorageManagerSignedPreKeyMetadataCollection"
                case .pni: "TSStorageManagerPNISignedPreKeyMetadataCollection"
                }
            }(),
        )
        self.preKeyStore = preKeyStore
    }

    func setReplacedAtToNowIfNil(exceptFor justUploadedSignedPreKeyId: UInt32, tx: DBWriteTransaction) {
        preKeyStore.setReplacedAtIfNil(
            to: Date(),
            in: .signed,
            identity: self.identity,
            isOneTime: false,
            exceptFor: [justUploadedSignedPreKeyId],
            tx: tx,
        )
    }

    func setLastSuccessfulRotationDate(_ date: Date, tx: DBWriteTransaction) {
        metadataStore.writeValue(date, forKey: lastPreKeyRotationDate, tx: tx)
    }

    func getLastSuccessfulRotationDate(tx: DBReadTransaction) -> Date? {
        return metadataStore.fetchValue(Date.self, forKey: lastPreKeyRotationDate, tx: tx)
    }

    func removeMetadata(tx: DBWriteTransaction) {
        metadataStore.removeAll(tx: tx)
    }

    func allocatePreKeyId(tx: DBWriteTransaction) -> UInt32 {
        return preKeyStore.allocatePreKeyIds(
            in: self.metadataStore,
            lastPreKeyIdKey: Constants.lastKeyId,
            count: 1,
            tx: tx,
        ).upperBound
    }

    public static func generateSignedPreKey(
        keyId: UInt32,
        signedBy identityKey: PrivateKey,
    ) -> LibSignalClient.SignedPreKeyRecord {
        Logger.info("generating signed pre key \(keyId)")
        let privateKey = PrivateKey.generate()
        return try! LibSignalClient.SignedPreKeyRecord(
            id: keyId,
            timestamp: Date().ows_millisecondsSince1970,
            privateKey: privateKey,
            signature: identityKey.generateSignature(message: privateKey.publicKey.serialize()),
        )
    }

    func storeSignedPreKey(_ signedPreKey: LibSignalClient.SignedPreKeyRecord, tx: DBWriteTransaction) {
        preKeyStore.forIdentity(self.identity).upsertPreKeyRecord(
            signedPreKey.serialize(),
            keyId: signedPreKey.id,
            in: .signed,
            isOneTime: false,
            tx: tx,
        )
    }

    func storeSignedPreKeyFromRegistration(_ signedPreKey: LibSignalClient.SignedPreKeyRecord, tx: DBWriteTransaction) {
        storeSignedPreKey(signedPreKey, tx: tx)
        metadataStore.writeValue(Int64(safeCast: signedPreKey.id), forKey: Constants.lastKeyId, tx: tx)
        setReplacedAtToNowIfNil(exceptFor: signedPreKey.id, tx: tx)
    }
}
