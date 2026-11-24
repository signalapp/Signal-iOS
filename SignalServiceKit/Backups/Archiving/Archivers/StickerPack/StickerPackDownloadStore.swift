//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB

/// This store holds a record of sticker packs that have either been restored from
/// a backup or remotely inserted from storage service, but whose full data has not been downloaded.
/// Post-restore or storage service merge, items listed here will be asynchronously passed to
/// StickerManager, downloaded, and persisted as usable StickerPack objects.
struct StickerPackDownloadStore {

    private typealias Record = QueuedStickerPackDownload

    /// "Enqueue" a sticker pack from a backup or storage service for download.
    /// Doesn't actually trigger a download; this is delegated to the TaskQueueLoader
    /// in StickerManager
    func enqueue(packId: Data, packKey: Data, sortOrder: Int64?, wasLocallyInitiated: Bool, tx: DBWriteTransaction) {
        failIfThrows {
            // If this record is already in the queue, don't insert a second copy unless it has a different sortOrder.
            if
                let existing = try Record
                    .filter(Column(Record.CodingKeys.packId) == packId)
                    .fetchOne(tx.database)
            {
                if let sortOrder, existing.sortOrder != sortOrder {
                    try Record
                        .filter(Column(Record.CodingKeys.packId) == packId)
                        .updateAll(tx.database, Column(Record.CodingKeys.sortOrder).set(to: sortOrder))
                }
                return
            }

            var record = Record(packId: packId, packKey: packKey, sortOrder: sortOrder, wasLocallyInitiated: wasLocallyInitiated)
            try record.insert(tx.database)
        }
    }

    /// Read rows off the queue one by one, calling the block for each.
    /// - Parameter block
    /// A block executed for each enumerated record. Returns `true` if
    /// enumeration should continue, and `false` otherwise.
    func iterateAllEnqueued(
        tx: DBReadTransaction,
        block: (QueuedStickerPackDownload) throws(CancellationError) -> Bool,
    ) throws(CancellationError) {
        var cursor = FailIfThrowsRecordCursor {
            try Record
                .order([Column(Record.CodingKeys.id).desc])
                .fetchCursor(tx.database)
        }

        while let record = cursor.next(), try block(record) {}
    }

    /// Return the top `count` rows of the download queue.
    func peek(
        count: UInt,
        tx: DBReadTransaction,
    ) -> [QueuedStickerPackDownload] {
        return failIfThrows {
            try Record
                .order([Column(Record.CodingKeys.id).asc])
                .limit(Int(count))
                .fetchAll(tx.database)
        }
    }

    /// Remove the record from the download queue.
    func removeRecordFromQueue(
        recordId: QueuedStickerPackDownload.RowId,
        tx: DBWriteTransaction,
    ) {
        failIfThrows {
            try Record
                .filter(Column(Record.CodingKeys.id) == recordId)
                .deleteAll(tx.database)
        }
    }
}
