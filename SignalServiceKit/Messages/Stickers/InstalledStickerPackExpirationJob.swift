//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Responsible for cleaning up expired uninstalled ``StickerPackRecord``s.
///
/// Uninstalling a pack leaves its row in place, with `uninstalledAt` set,
/// so StorageService can resolve out-of-order or racing updates from other
/// devices. Once that row has been uninstalled for long enough, this job deletes it.
public final class InstalledStickerPackExpirationJob: ExpirationJob<StickerPackRecord> {
    static let uninstalledAtExpiresAt: TimeInterval = 45 * .day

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
            logger: PrefixedLogger(prefix: "[InstalledStickerPackExpJob]"),
        )
    }

    // MARK: -

    override public func nextExpiringElement(tx: DBReadTransaction) -> StickerPackRecord? {
        return stickerPackStore.oldestUninstalledStickerPack(tx: tx)
    }

    override public func expirationDate(ofElement record: StickerPackRecord) -> Date {
        guard record.uninstalledAt != 0 else {
            owsFailDebug("Only uninstalled records should expire.")
            return .distantFuture
        }
        return Date(millisecondsSince1970: UInt64(clamping: record.uninstalledAt))
            .addingTimeInterval(Self.uninstalledAtExpiresAt)
    }

    override public func deleteExpiredElement(_ record: StickerPackRecord, tx: DBWriteTransaction) {
        let didDelete = stickerPackStore.deleteUninstalledStickerPack(record, tx: tx)
        guard didDelete else {
            return
        }

        // Expire this record in storage service by calling recordPendingUpdates on a missing row
        let stickerPackId = StickerPackId(packId: record.packId)
        tx.addSyncCompletion { [storageServiceManager] in
            storageServiceManager.recordPendingUpdates(installedStickerPackIds: [stickerPackId])
        }
    }
}
