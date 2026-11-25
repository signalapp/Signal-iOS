//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB

public class StickerPackStore {

    func oldestUninstalledStickerPack(tx: DBReadTransaction) -> StickerPackRecord? {
        return failIfThrows {
            return try StickerPackRecord
                .filter(Column(StickerPackRecord.CodingKeys.uninstalledAt) != 0)
                .order(Column(StickerPackRecord.CodingKeys.uninstalledAt).asc)
                .fetchOne(tx.database)
        }
    }

    func deleteUninstalledStickerPack(_ record: StickerPackRecord, tx: DBWriteTransaction) -> Bool {
        return failIfThrows {
            let query = StickerPackRecord
                .filter(Column(StickerPackRecord.CodingKeys.id) == record.id)
                .filter(Column(StickerPackRecord.CodingKeys.uninstalledAt) != 0)

            // If an uninstalled pack was also hidden, we can't delete the row because we still need to persist the hidden status.
            return if DefaultStickerPack.isDefaultStickerPack(packId: record.packId) || record.isHidden {
                try query.updateAll(
                    tx.database,
                    [
                        Column(StickerPackRecord.CodingKeys.isInstalled).set(to: false),
                        Column(StickerPackRecord.CodingKeys.uninstalledAt).set(to: 0),
                    ],
                ) > 0
            } else {
                try query.deleteAll(tx.database) > 0
            }
        }
    }

    func installedAndUninstalledStickerPacks(tx: DBReadTransaction) -> [StickerPackRecord] {
        return failIfThrows {
            return try StickerPackRecord
                .filter(
                    Column(StickerPackRecord.CodingKeys.isInstalled) == true
                        || Column(StickerPackRecord.CodingKeys.uninstalledAt) > 0,
                )
                .fetchAll(tx.database)
        }
    }
}
