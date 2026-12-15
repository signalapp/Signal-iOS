//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import GRDB
import LibSignalClient

struct ProfileEtagRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "ProfileEtag"

    enum CodingKeys: String, CodingKey, ColumnExpression {
        case recipientId
        case etag
        case profileKey
    }

    let recipientId: SignalRecipient.RowId
    let etag: Data
    let profileKey: ByteArrayCodable<ProfileKey>
}

/// Remembers the etag of each saved profile so later fetches can skip
/// unchanged profiles.
///
/// An etag only applies to the profile key it was fetched with, so changing
/// the key ignores it.
struct ProfileEtagStore {
    func etag(
        recipientId: SignalRecipient.RowId,
        profileKey: ProfileKey,
        tx: DBReadTransaction,
    ) -> ProfileEtag? {
        let record = failIfThrows {
            try ProfileEtagRecord.fetchOne(tx.database, key: recipientId)
        }
        guard let record, record.profileKey.wrappedValue.serialize() == profileKey.serialize() else {
            return nil
        }
        return record.etag
    }

    func setEtag(
        _ etag: ProfileEtag?,
        recipientId: SignalRecipient.RowId,
        profileKey: ProfileKey,
        tx: DBWriteTransaction,
    ) {
        failIfThrows {
            guard let etag else {
                try ProfileEtagRecord.deleteOne(tx.database, key: recipientId)
                return
            }
            let record = ProfileEtagRecord(
                recipientId: recipientId,
                etag: etag,
                profileKey: ByteArrayCodable(profileKey),
            )
            try record.save(tx.database)
        }
    }

    func deleteEtag(recipientId: SignalRecipient.RowId, tx: DBWriteTransaction) {
        failIfThrows {
            try ProfileEtagRecord.deleteOne(tx.database, key: recipientId)
        }
    }
}
