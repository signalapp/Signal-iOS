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
            // If an uninstalled pack was recently unhidden, we keep the row to make sure the value persists for hidden packs in storage service.
            return if DefaultStickerPack.isDefaultStickerPack(packId: record.packId) || record.isHidden || record.unhiddenAt > 0 {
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

    func oldestUnhiddenStickerPack(tx: DBReadTransaction) -> StickerPackRecord? {
        return failIfThrows {
            return try StickerPackRecord
                .filter(Column(StickerPackRecord.CodingKeys.unhiddenAt) != 0)
                .order(Column(StickerPackRecord.CodingKeys.unhiddenAt).asc)
                .fetchOne(tx.database)
        }
    }

    func deleteUnhiddenStickerPack(_ record: StickerPackRecord, tx: DBWriteTransaction) -> Bool {
        return failIfThrows {
            let query = StickerPackRecord
                .filter(Column(StickerPackRecord.CodingKeys.id) == record.id)
                .filter(Column(StickerPackRecord.CodingKeys.unhiddenAt) != 0)

            // If an unhidden pack is installed, keep the row.
            // If an unhidden pack was recently uninstalled, we keep the row to make sure the value persists for installed packs in storage service.
            return if DefaultStickerPack.isDefaultStickerPack(packId: record.packId) || record.isInstalled || record.uninstalledAt > 0 {
                try query.updateAll(
                    tx.database,
                    [
                        Column(StickerPackRecord.CodingKeys.unhiddenAt).set(to: 0),
                    ],
                ) > 0
            } else {
                try query.deleteAll(tx.database) > 0
            }
        }
    }

    func hiddenAndUnhiddenStickerPacks(tx: DBReadTransaction) -> [StickerPackRecord] {
        return failIfThrows {
            return try StickerPackRecord
                .filter(
                    Column(StickerPackRecord.CodingKeys.isHidden) == true
                        || Column(StickerPackRecord.CodingKeys.unhiddenAt) > 0,
                )
                .fetchAll(tx.database)
        }
    }
}
