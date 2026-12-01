//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

/// Responsible for deletion of ``TSPrivateStoryThread``s, which represent story
/// distribution lists.
public protocol PrivateStoryThreadDeletionManager {
    /// Fetches the timestamp at which the story distribution list with
    /// the given identifier was deleted.
    ///
    /// - Note
    /// Deleted story distribution lists are marked as deleted and kept for a
    /// period of time to ensure proper syncing across devices (i.e., via
    /// Storage Service) before being purged from disk.
    func deletedAtTimestamp(
        forDistributionListIdentifier identifier: Data,
        tx: DBReadTransaction,
    ) -> UInt64?

    /// Marks the story distribution list with the given identifier as deleted
    /// at the given timestamp.
    ///
    /// - Note
    /// Deleted story distribution lists are marked as deleted and kept for a
    /// period of time to ensure proper syncing across devices (i.e., via
    /// Storage Service) before being purged from disk.
    func recordDeletedAtTimestamp(
        _ timestamp: UInt64,
        forDistributionListIdentifier identifier: Data,
        tx: DBWriteTransaction,
    )

    /// All distribution list identifiers currently marked as deleted.
    func allDeletedIdentifiers(tx: DBReadTransaction) -> [Data]

    /// Purges any distribution list identifiers marked as deleted sufficiently
    /// long ago.
    func cleanUpDeletedTimestamps(tx: DBWriteTransaction)
}

// MARK: -

final class PrivateStoryThreadDeletionManagerImpl: PrivateStoryThreadDeletionManager {
    private let logger = PrefixedLogger(prefix: "PvtStoryThreadDelMgr")

    private let dateProvider: DateProvider
    private let deletedAtTimestampStore: NewKeyValueStore
    private let remoteConfigProvider: any RemoteConfigProvider
    private let storageServiceManager: any StorageServiceManager
    private let threadDeletionManager: any ThreadDeletionManager
    private let threadStore: any ThreadStore
    private let tsAccountManager: any TSAccountManager

    init(
        dateProvider: @escaping DateProvider,
        remoteConfigProvider: any RemoteConfigProvider,
        storageServiceManager: any StorageServiceManager,
        threadDeletionManager: any ThreadDeletionManager,
        threadStore: any ThreadStore,
        tsAccountManager: any TSAccountManager,
    ) {
        self.dateProvider = dateProvider
        self.deletedAtTimestampStore = NewKeyValueStore(collection: "TSPrivateStoryThread+DeletedAtTimestamp")
        self.remoteConfigProvider = remoteConfigProvider
        self.storageServiceManager = storageServiceManager
        self.threadDeletionManager = threadDeletionManager
        self.threadStore = threadStore
        self.tsAccountManager = tsAccountManager
    }

    func deletedAtTimestamp(
        forDistributionListIdentifier identifier: Data,
        tx: DBReadTransaction,
    ) -> UInt64? {
        guard let uniqueId = identifier.uuidString else { return nil }
        return deletedAtTimestampStore.fetchValue(UInt64.self, forKey: uniqueId, tx: tx)
    }

    func recordDeletedAtTimestamp(
        _ timestamp: UInt64,
        forDistributionListIdentifier identifier: Data,
        tx: DBWriteTransaction,
    ) {
        guard timeInterval(sinceTimestamp: timestamp) < remoteConfigProvider.currentConfig().messageQueueTime else {
            logger.warn("Ignorning stale deleted at timestamp.")
            return
        }

        guard let uniqueId = identifier.uuidString else {
            return
        }

        if uniqueId == TSPrivateStoryThread.myStoryUniqueId {
            owsFailDebug("Refusing to record My Story as deleted.", logger: logger)
            return
        }

        deletedAtTimestampStore.writeValue(timestamp, forKey: uniqueId, tx: tx)
    }

    func allDeletedIdentifiers(tx: DBReadTransaction) -> [Data] {
        deletedAtTimestampStore.fetchKeys(tx: tx).compactMap { UUID(uuidString: $0)?.data }
    }

    func cleanUpDeletedTimestamps(tx: DBWriteTransaction) {
        guard let localIdentifiers = tsAccountManager.localIdentifiers(tx: tx) else {
            Logger.warn("skipping private story cleanup because we've never been registered")
            return
        }
        var deletedIdentifiers = [Data]()
        for identifier in deletedAtTimestampStore.fetchKeys(tx: tx) {
            guard
                let timestamp = deletedAtTimestampStore.fetchValue(
                    UInt64.self,
                    forKey: identifier,
                    tx: tx,
                ),
                timeInterval(sinceTimestamp: timestamp) > remoteConfigProvider.currentConfig().messageQueueTime
            else { continue }

            deletedAtTimestampStore.removeValue(forKey: identifier, tx: tx)

            /// If we still have a private story thread for this deleted
            /// timestamp, it's now safe to purge it from the database.
            if let thread = threadStore.fetchThread(uniqueId: identifier, tx: tx) as? TSPrivateStoryThread {
                threadDeletionManager.deleteThreads(
                    [thread],
                    sendDeleteForMeSyncMessage: false,
                    updateStorageService: false,
                    localIdentifiers: localIdentifiers,
                    tx: tx,
                )
            }

            UUID(uuidString: identifier).map { deletedIdentifiers.append($0.data) }
        }

        storageServiceManager.recordPendingUpdates(updatedStoryDistributionListIds: deletedIdentifiers)
    }

    private func timeInterval(sinceTimestamp timestamp: UInt64) -> TimeInterval {
        let timestampDate = Date(millisecondsSince1970: timestamp)
        return dateProvider().timeIntervalSince(timestampDate)
    }
}

// MARK: -

private extension Data {
    var uuidString: String? {
        return UUID(data: self)?.uuidString
    }
}
