//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import GRDB
import LibSignalClient
import Testing

@testable import SignalServiceKit

struct ProfileEtagStoreTests {
    private let profileKey = try! ProfileKey(contents: Data(repeating: 1, count: 32))
    private let db = InMemoryDB()
    private let store = ProfileEtagStore()
    private let recipient: SignalRecipient

    init() throws {
        recipient = try db.write { tx in
            try SignalRecipient.insertRecord(aci: Aci.randomForTesting(), tx: tx)
        }
        db.write { tx in
            store.setEtag(Data([1]), recipientId: recipient.id, profileKey: profileKey, tx: tx)
        }
    }

    private func insertRecipient() throws -> SignalRecipient {
        return try db.write { tx in
            try SignalRecipient.insertRecord(aci: Aci.randomForTesting(), tx: tx)
        }
    }

    private func etag(
        recipientId: SignalRecipient.RowId? = nil,
        profileKey: ProfileKey? = nil,
    ) -> ProfileEtag? {
        return db.read { tx in
            store.etag(
                recipientId: recipientId ?? recipient.id,
                profileKey: profileKey ?? self.profileKey,
                tx: tx,
            )
        }
    }

    @Test
    func returnsEtagForSameProfileKey() {
        #expect(etag() == Data([1]))
    }

    @Test
    func ignoresEtagForOtherProfileKey() throws {
        #expect(etag(profileKey: try ProfileKey(contents: Data(repeating: 2, count: 32))) == nil)
    }

    @Test
    func ignoresEtagForOtherRecipient() throws {
        #expect(etag(recipientId: try insertRecipient().id) == nil)
    }

    @Test
    func settingAgainReplacesEtag() {
        db.write { tx in
            store.setEtag(Data([2]), recipientId: recipient.id, profileKey: profileKey, tx: tx)
        }
        #expect(etag() == Data([2]))
    }

    @Test
    func settingNilRemovesEtag() {
        db.write { tx in
            store.setEtag(nil, recipientId: recipient.id, profileKey: profileKey, tx: tx)
        }
        #expect(etag() == nil)
    }

    @Test
    func storesProfileKeyAsBlob() throws {
        let row = try db.read { tx in
            try Row.fetchOne(
                tx.database,
                sql: "SELECT typeof(profileKey) AS type, profileKey FROM ProfileEtag WHERE recipientId = ?",
                arguments: [recipient.id],
            )
        }
        let unwrappedRow = try #require(row)
        #expect(unwrappedRow["type"] as String == "blob")
        #expect(unwrappedRow["profileKey"] as Data == profileKey.serialize())
    }

    @Test
    func deletingRecipientRemovesEtag() throws {
        try db.write { tx in
            try tx.database.execute(sql: "DELETE FROM model_SignalRecipient WHERE id = ?", arguments: [recipient.id])
        }
        let count = try db.read { tx in
            try ProfileEtagRecord.fetchCount(tx.database)
        }
        #expect(count == 0)
    }
}
