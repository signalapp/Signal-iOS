//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Responsible for cleaning up expired unhidden ``StickerPackRecord``s.
///
/// Unhiding a pack leaves its `unhiddenAt` set so StorageService can resolve
/// out-of-order or racing updates from other devices. Once that pack has been
/// unhidden for long enough, this job clears that marker (deleting the row if
/// it only existed to track the unhidden state).
public final class HiddenStickerPackExpirationJob: ExpirationJob<StickerPackRecord> {
    static let unhiddenAtExpiresAt: TimeInterval = 45 * .day

    private let stickerPackStore: StickerPackStore
    private let storageServiceManager: any StorageServiceManager

    init(
        dateProvider: @escaping DateProvider,
        db: DB,
        stickerPackStore: StickerPackStore,
        storageServiceManager: any StorageServiceManager,
    ) {
        self.stickerPackStore = stickerPackStore
        self.storageServiceManager = storageServiceManager

        super.init(
            dateProvider: dateProvider,
            db: db,
            logger: PrefixedLogger(prefix: "[HiddenStickerPackExpJob]"),
        )
    }

    // MARK: -

    override public func nextExpiringElement(tx: DBReadTransaction) -> StickerPackRecord? {
        return stickerPackStore.oldestUnhiddenStickerPack(tx: tx)
    }

    override public func expirationDate(ofElement record: StickerPackRecord) -> Date {
        guard record.unhiddenAt != 0 else {
            owsFailDebug("Only unhidden records should expire.")
            return .distantFuture
        }
        return Date(millisecondsSince1970: UInt64(clamping: record.unhiddenAt))
            .addingTimeInterval(Self.unhiddenAtExpiresAt)
    }

    override public func deleteExpiredElement(_ record: StickerPackRecord, tx: DBWriteTransaction) {
        let didDelete = stickerPackStore.deleteUnhiddenStickerPack(record, tx: tx)
        guard didDelete else {
            return
        }

        // Expire this record in storage service by calling recordPendingUpdates on a row that's no longer hidden/unhidden
        let stickerPackId = StickerPackId(packId: record.packId)
        tx.addSyncCompletion { [storageServiceManager] in
            storageServiceManager.recordPendingUpdates(hiddenStickerPackIds: [stickerPackId])
        }
    }
}
