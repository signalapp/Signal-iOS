//
// Copyright 2019 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

// Stickers
//
// * Stickers are either "installed" or not.
// * We can only send installed stickers.
// * When we receive a sticker, we download it like any other attachment...
//   ...unless we have it installed in which case we skip the download as
//   an optimization.
//
// Sticker Packs
//
// * Some "default" sticker packs ship in the app. See DefaultStickerPack.
//   Some "default" packs auto-install, others don't.
// * Other packs can be installed from "sticker pack shares" and "sticker pack URLs".
// * There are also "known" packs, e.g. packs the client knows about because
//   we received a sticker from that pack.
// * All of the above (default packs, packs installed from shares, known packs)
//   show up in the sticker management view.  Those that are installed are
//   shown as such; the others are shown as "available".
// * We download pack manifests & covers for "default" but not "known" packs.
//   Once we've download the manifest the pack is "saved" but not "installed".
// * We discard sticker and pack info once it is no longer in use.

public enum StickerFavoriteError: Error {
    case limitReached
}

public class StickerManager {

    // MARK: - Constants

    public static let packKeyLength: UInt = 32
    public static let maxStickerFavorites: Int = 500

    // MARK: - Notifications

    public static let packsDidChange = Notification.Name("packsDidChange")
    public static let stickersOrPacksDidChange = Notification.Name("stickersOrPacksDidChange")
    public static let recentStickersDidChange = Notification.Name("recentStickersDidChange")
    public static let favoriteStickersDidChange = Notification.Name("favoriteStickersDidChange")

    private let packsDidChangeEvent: DebouncedEvent = DebouncedEvents.build(
        mode: .firstLast,
        maxFrequencySeconds: 0.5,
        onQueue: .global(),
        notifyBlock: {
            NotificationCenter.default.postOnMainThread(name: packsDidChange, object: nil)
            NotificationCenter.default.postOnMainThread(name: stickersOrPacksDidChange, object: nil)
        },
    )

    private let stickersDidChangeEvent: DebouncedEvent = DebouncedEvents.build(
        mode: .firstLast,
        maxFrequencySeconds: 0.5,
        onQueue: .global(),
        notifyBlock: {
            NotificationCenter.default.postOnMainThread(name: stickersOrPacksDidChange, object: nil)
        },
    )

    // MARK: - Properties

    private let store = NewKeyValueStore(collection: "recentStickers")
    private let emojiMapStore = NewKeyValueStore(collection: "emojiMap")

    public enum InstallMode: Int {
        case doNotInstall
        case install
        // For default packs that should be auto-installed,
        // we only want to install the first time we save them.
        // If a user subsequently uninstalls the pack, we want
        // to honor that.
        case installIfUnsaved
    }

    private let queueLoader: TaskQueueLoader<StickerPackDownloadTaskRunner>

    private let interactionStore: InteractionStore
    private let db: DB
    private let attachmentStore: AttachmentStore
    private let attachmentDownloadStore: AttachmentDownloadStore
    private let tsAccountManager: TSAccountManager
    private let messageSenderJobQueue: MessageSenderJobQueue
    private let _cacheDirUrl: URL?
    private let stickerFavoriteStore: StickerFavoriteStore
    private let stickerPackStore: StickerPackStore
    private let dateProvider: DateProvider
    private let storageServiceManager: StorageServiceManager
    private let stickerDownloader: any StickerDownloader
    private let stickerPackDownloadStore: StickerPackDownloadStore

    private let installStickerOperationQueue = KeyedConcurrentTaskQueue<String>(concurrentLimitPerKey: 1)
    private let favoriteStickerOperationQueue = KeyedConcurrentTaskQueue<String>(concurrentLimitPerKey: 1)

    // MARK: - Initializers

    init(
        appReadiness: AppReadiness,
        dateProvider: @escaping DateProvider,
        attachmentStore: AttachmentStore,
        attachmentDownloadStore: AttachmentDownloadStore,
        tsAccountManager: TSAccountManager,
        messageSenderJobQueue: MessageSenderJobQueue,
        interactionStore: InteractionStore,
        cacheDirUrl: URL? = nil,
        stickerFavoriteStore: StickerFavoriteStore,
        stickerPackStore: StickerPackStore,
        storageServiceManager: StorageServiceManager,
        stickerDownloader: (any StickerDownloader),
        db: DB,
    ) {
        let stickerPackDownloadStore = StickerPackDownloadStore()
        let runner = StickerPackDownloadTaskRunner(
            store: StickerPackDownloadTaskRecordStore(
                store: stickerPackDownloadStore,
            ),
            db: db,
            stickerDownloader: stickerDownloader,
        )
        self.queueLoader = TaskQueueLoader(
            maxConcurrentTasks: 4,
            dateProvider: dateProvider,
            db: db,
            runner: runner,
        )

        self.attachmentStore = attachmentStore
        self.attachmentDownloadStore = attachmentDownloadStore
        self.tsAccountManager = tsAccountManager
        self.messageSenderJobQueue = messageSenderJobQueue
        self.interactionStore = interactionStore
        self._cacheDirUrl = cacheDirUrl
        self.db = db
        self.stickerFavoriteStore = stickerFavoriteStore
        self.stickerPackStore = stickerPackStore
        self.dateProvider = dateProvider
        self.storageServiceManager = storageServiceManager
        self.stickerDownloader = stickerDownloader
        self.stickerPackDownloadStore = stickerPackDownloadStore

        runner.stickerManager = self

        // Resume sticker and sticker pack downloads when app is ready.
        appReadiness.runNowOrWhenMainAppDidBecomeReadyAsync { [self] in
            downloadPendingStickerPacks()
            scheduleDownloadPendingFavoritedStickers()
        }

        _ = NotificationCenter.default.addObserver(
            name: .registrationStateDidChange,
            block: { [weak self] _ in
                guard let self else { return }
                downloadPendingStickerPacks()
                scheduleDownloadPendingFavoritedStickers()
            },
        )
    }

    // MARK: -

    private let downloadPendingStickerPacksTaskQueue = SerialTaskQueue()

    // The sticker manager is responsible for downloading more than one kind
    // of content; those downloads can fail.  Therefore the sticker manager
    // retries those downloads, sometimes in response to user activity.
    public func downloadPendingStickerPacks() {
        downloadPendingStickerPacksTaskQueue.enqueue { [self] in
            guard tsAccountManager.registrationStateWithMaybeSneakyTransaction.isRegistered else {
                return
            }

            try? await queueLoader.loadAndRunTasks()

            // Try to download the manifests for "default" sticker packs.
            let manifestDownloadPromises = tryToDownloadDefaultStickerPacks()
            for promise in manifestDownloadPromises {
                try? await promise.awaitable()
            }

            // Try to download the stickers for "installed" sticker packs.
            let stickerDownloadPromises = db.read { tx in
                ensureAllStickerDownloadsAsync(tx: tx)
            }
            for promise in stickerDownloadPromises {
                try? await promise.awaitable()
            }
        }
    }

    // MARK: - Paths

    private class func ensureCacheDirUrl() -> URL {
        var url = URL(fileURLWithPath: OWSFileSystem.appSharedDataDirectoryPath())
        url.appendPathComponent("StickerManager")
        OWSFileSystem.ensureDirectoryExists(url.path)
        return url
    }

    private static let defaultCacheDirUrl = {
        return ensureCacheDirUrl()
    }()

    public func cacheDirUrl() -> URL {
        if let cacheDirUrl = self._cacheDirUrl {
            return cacheDirUrl
        } else {
            return Self.defaultCacheDirUrl
        }
    }

    private static let defaultFavoritesCacheDirUrl: URL = {
        let url = defaultCacheDirUrl.appendingPathComponent("Favorites")
        OWSFileSystem.ensureDirectoryExists(url.path)
        return url
    }()

    public func favoritesCacheDirUrl() -> URL {
        return _cacheDirUrl?.appendingPathComponent("Favorites") ?? Self.defaultFavoritesCacheDirUrl
    }

    // MARK: - Sticker Packs

    public func allVisibleStickerPacks(transaction: DBReadTransaction) -> [StickerPackRecord] {
        return StickerPackRecord.fetchAll(tx: transaction).filter {
            $0.isVisible()
        }
    }

    public func allHiddenStickerPacks(transaction: DBReadTransaction) -> [StickerPackRecord] {
        return StickerPackRecord.allHiddenStickerPacks(tx: transaction)
    }

    public func installedStickerPacks(transaction: DBReadTransaction) -> [StickerPackRecord] {
        return allVisibleStickerPacks(transaction: transaction).filter {
            $0.isInstalled
        }.sorted {
            if $0.sortOrder != $1.sortOrder {
                $0.sortOrder < $1.sortOrder
            } else {
                $0.packId.hexadecimalString < $1.packId.hexadecimalString
            }
        }
    }

    public func isStickerPackSaved(stickerPackInfo: StickerPackInfo, transaction: DBReadTransaction) -> Bool {
        return fetchStickerPack(stickerPackInfo: stickerPackInfo, transaction: transaction)?.isVisible() ?? false
    }

    public func uninstallStickerPack(
        stickerPackInfo: StickerPackInfo,
        wasLocallyInitiated: Bool,
        uninstalledAt: UInt64? = nil,
        transaction: DBWriteTransaction,
    ) {
        uninstallStickerPacks(stickerPackInfos: [stickerPackInfo], wasLocallyInitiated: wasLocallyInitiated, uninstalledAt: uninstalledAt, transaction: transaction)
    }

    public func uninstallStickerPacks(
        stickerPackInfos: [StickerPackInfo],
        wasLocallyInitiated: Bool,
        uninstalledAt: UInt64? = nil,
        transaction: DBWriteTransaction,
    ) {
        let uninstalledAt = uninstalledAt ?? dateProvider().ows_millisecondsSince1970
        let packs: [StickerPackInfo] = stickerPackInfos.compactMap { stickerPackInfo in
            guard var stickerPack = fetchStickerPack(stickerPackInfo: stickerPackInfo, transaction: transaction) else {
                Logger.info("Skipping uninstall; not saved or installed.")
                return nil
            }

            if !stickerPack.isInstalled {
                Logger.info("Skipping uninstall; not installed.")
                return nil
            }

            let isDefaultStickerPack = DefaultStickerPack.isDefaultStickerPack(packId: stickerPackInfo.packId)
            let shouldRemove = !isDefaultStickerPack

            if shouldRemove {
                uninstallSticker(stickerInfo: stickerPack.coverInfo, transaction: transaction)

                for stickerInfo in stickerPack.stickerInfos() {
                    if stickerInfo == stickerPack.coverInfo {
                        // Don't uninstall the cover for saved packs.
                        continue
                    }
                    uninstallSticker(stickerInfo: stickerInfo, transaction: transaction)
                }

            }

            stickerPack.updateWith(uninstalledAt: uninstalledAt, tx: transaction)
            if (wasLocallyInitiated) {
                transaction.addSyncCompletion {
                    self.storageServiceManager.recordPendingUpdates(
                        installedStickerPackIds: [StickerPackId(packId: stickerPack.packId)],
                    )
                }
            }

            return stickerPackInfo
        }

        if !packs.isEmpty {
            if wasLocallyInitiated {
                enqueueStickerSyncMessage(
                    operationType: .remove,
                    packs: packs,
                    transaction: transaction,
                )
            }

            transaction.addSyncCompletion {
                self.packsDidChangeEvent.requestNotify()
            }
        }
    }

    public func installStickerPack(
        stickerPack: StickerPackRecord,
        wasLocallyInitiated: Bool,
        transaction: DBWriteTransaction,
    ) {
        upsertStickerPack(
            stickerPack: stickerPack,
            installMode: .install,
            wasLocallyInitiated: wasLocallyInitiated,
            transaction: transaction,
        )
    }

    public func hideStickerPack(
        packInfo: StickerPackInfo,
        wasLocallyInitiated: Bool,
        transaction: DBWriteTransaction,
    ) {
        let isDefaultStickerPack = DefaultStickerPack.isDefaultStickerPack(packId: packInfo.packId)
        guard !isDefaultStickerPack else {
            owsFailDebug("Skipping hiding, can't hide a default sticker pack")
            return
        }

        if let stickerPack = fetchStickerPack(stickerPackInfo: packInfo, transaction: transaction) {
            // Existing local record, uninstall, and then replace with hidden stub
            guard !stickerPack.isHidden else {
                Logger.info("Skipping hiding, pack is already hidden.")
                return
            }

            var uninstalledAt = stickerPack.uninstalledAt
            if stickerPack.isInstalled {
                // Uninstall sticker pack
                let now = dateProvider().ows_millisecondsSince1970
                uninstallStickerPack(
                    stickerPackInfo: stickerPack.info,
                    wasLocallyInitiated: wasLocallyInitiated,
                    uninstalledAt: now,
                    transaction: transaction,
                )
                uninstalledAt = Int64(clamping: now)
            } else if !stickerPack.isTombstone {
                // Sticker pack is already uninstalled, just uninstall cover sticker
                uninstallSticker(stickerInfo: stickerPack.coverInfo, transaction: transaction)
            }

            // Hidden packs only need their pack info, so replace the full record with a stub.
            stickerPack.delete(tx: transaction)
            var hiddenStub = StickerPackRecord.hiddenStub(info: packInfo, uninstalledAt: uninstalledAt)
            hiddenStub.insert(tx: transaction)
        } else {
            // No local record, just insert hidden stub
            var hiddenStub = StickerPackRecord.hiddenStub(info: packInfo)
            hiddenStub.insert(tx: transaction)
        }

        transaction.addSyncCompletion {
            if wasLocallyInitiated {
                self.storageServiceManager.recordPendingUpdates(hiddenStickerPackIds: [StickerPackId(packId: packInfo.packId)])
            }
            self.packsDidChangeEvent.requestNotify()
        }
    }

    // Removes a hidden pack and replaces it with an unhidden tombstone (similar to a remote unhidden record)
    public func unhideStickerPack(
        packInfo: StickerPackInfo,
        transaction: DBWriteTransaction,
    ) {
        guard let stickerPack = fetchStickerPack(stickerPackInfo: packInfo, transaction: transaction), stickerPack.isHidden else {
            Logger.info("Skipping unhide, pack is not hidden.")
            return
        }

        stickerPack.delete(tx: transaction)
        var tombstone = StickerPackRecord.tombstone(
            packId: packInfo.packId,
            uninstalledAt: stickerPack.uninstalledAt,
            unhiddenAt: Int64(clamping: dateProvider().ows_millisecondsSince1970),
        )
        tombstone.insert(tx: transaction)

        transaction.addSyncCompletion {
            self.storageServiceManager.recordPendingUpdates(hiddenStickerPackIds: [StickerPackId(packId: packInfo.packId)])
            self.packsDidChangeEvent.requestNotify()
        }
    }

    public func fetchStickerPack(stickerPackInfo: StickerPackInfo, transaction: DBReadTransaction) -> StickerPackRecord? {
        fetchStickerPack(stickerPackId: stickerPackInfo.packId, transaction: transaction)
    }

    public func fetchStickerPack(stickerPackId: Data, transaction: DBReadTransaction) -> StickerPackRecord? {
        let uniqueId = stickerPackId.hexadecimalString
        return StickerPackRecord.fetch(uniqueId: uniqueId, tx: transaction)
    }

    private func tryToDownloadAndSaveStickerPack(
        stickerPackInfo: StickerPackInfo,
        installMode: InstallMode,
        wasLocallyInitiated: Bool,
    ) -> Promise<Void> {
        return Promise.wrapAsync { [self] in
            let stickerPack = try await stickerDownloader.downloadStickerPack(stickerPackInfo: stickerPackInfo)
            await db.awaitableWrite { tx in
                upsertStickerPack(
                    stickerPack: stickerPack,
                    installMode: installMode,
                    wasLocallyInitiated: wasLocallyInitiated,
                    transaction: tx,
                )
            }
        }
    }

    public func reorder(
        packInfos: [StickerPackInfo],
        transaction: DBWriteTransaction,
    ) {
        let packs: [StickerPackRecord] = packInfos.compactMap { info in
            guard let stickerPack = fetchStickerPack(stickerPackInfo: info, transaction: transaction) else {
                Logger.info("Can't find pack, skipping reordering for this pack.")
                return nil
            }
            return stickerPack
        }

        for (index, var pack) in packs.enumerated() {
            pack.updateWith(sortOrder: Int64(index), tx: transaction)
        }

        transaction.addSyncCompletion {
            // We only need to notify the sticker keyboard
            self.stickersDidChangeEvent.requestNotify()
        }

        storageServiceManager.recordPendingUpdates(installedStickerPackIds: packs.map { StickerPackId(packId: $0.packId) })
    }

    private func upsertStickerPack(
        stickerPack stickerPackParam: StickerPackRecord,
        installMode: InstallMode,
        wasLocallyInitiated: Bool,
        sortOrder: Int64? = nil,
        transaction: DBWriteTransaction,
    ) {
        // If we re-insert a sticker pack, make sure that it
        // has a new row id.
        var stickerPack = stickerPackParam
        stickerPack.id = nil

        let oldCopy = fetchStickerPack(stickerPackInfo: stickerPack.info, transaction: transaction)
        let wasSaved = oldCopy != nil

        // Record exists, but is a tombstone (remote deleted with limited information) or a hidden stub.
        // For example, a pack is remotely deleted and then you go to install it, we need to fill in all the information and remove the tombstone.
        if let oldCopy, oldCopy.isStub {
            oldCopy.delete(tx: transaction)
            stickerPack.insert(tx: transaction)
            // When [installMode] is .install, this is cleared but default stickers have [installMode] of .installIfUnsaved so we want to make sure they stay uninstalled in storage service
            stickerPack.updateWith(uninstalledAt: UInt64(clamping: oldCopy.uninstalledAt), tx: transaction)
            if oldCopy.isHidden {
                // Unhide a pack since it's been installed.
                stickerPack.updateWith(unhiddenAt: dateProvider().ows_millisecondsSince1970, tx: transaction)
                if wasLocallyInitiated {
                    transaction.addSyncCompletion {
                        self.storageServiceManager.recordPendingUpdates(hiddenStickerPackIds: [StickerPackId(packId: stickerPack.packId)])
                    }
                }
            } else if oldCopy.unhiddenAt > 0 {
                // This isn't necessary for the UX because we're already installing the pack which makes it visible.
                // Instead, this maintains correctness in storage service (this record should exist for 45 days).
                // As such, we let [HiddenStickerPackExpirationJob] properly clean this up instead of silently dropping it here.
                stickerPack.updateWith(unhiddenAt: UInt64(clamping: oldCopy.unhiddenAt), tx: transaction)
            }
        } else if let oldCopy { // Record already exists, eg default / uninstalled locally. We want to reinstall it and put it at the end of the list
            stickerPack.updateWith(isInstalled: oldCopy.isInstalled, sortOrder: sortOrder ?? oldCopy.sortOrder, tx: transaction)
        } else { // Record never existed, add it
            stickerPack.insert(tx: transaction)
        }

        if stickerPack.isInstalled, wasLocallyInitiated {
            enqueueStickerSyncMessage(
                operationType: .install,
                packs: [stickerPack.info],
                transaction: transaction,
            )
        }

        // If the pack is already installed, make sure all stickers are installed.
        let promise: Promise<Void>
        if stickerPack.isInstalled {
            promise = installStickerPackContents(stickerPack: stickerPack, transaction: transaction)
        } else {
            switch installMode {
            case .doNotInstall:
                promise = .value(())
            case .install:
                promise = self.markSavedStickerPackAsInstalled(
                    stickerPack: stickerPack,
                    wasLocallyInitiated: wasLocallyInitiated,
                    sortOrder: sortOrder,
                    transaction: transaction,
                )
            case .installIfUnsaved:
                if !wasSaved {
                    promise = self.markSavedStickerPackAsInstalled(
                        stickerPack: stickerPack,
                        wasLocallyInitiated: wasLocallyInitiated,
                        sortOrder: sortOrder,
                        transaction: transaction,
                    )
                } else {
                    promise = .value(())
                }
            }
        }

        transaction.addSyncCompletion {
            _ = promise.ensure {
                self.packsDidChangeEvent.requestNotify()
            }
        }
    }

    private func markSavedStickerPackAsInstalled(
        stickerPack: StickerPackRecord,
        wasLocallyInitiated: Bool,
        sortOrder: Int64? = nil,
        transaction: DBWriteTransaction,
    ) -> Promise<Void> {
        var stickerPack = stickerPack
        if stickerPack.isInstalled {
            return .value(())
        }

        // Use given sort order or put it at the end if null
        let sortOrder = sortOrder ?? StickerPackRecord.maxInstalledSortOrder(tx: transaction).map { $0 + 1 } ?? 0
        stickerPack.updateWith(isInstalled: true, sortOrder: sortOrder, tx: transaction)

        let promise = installStickerPackContents(stickerPack: stickerPack, transaction: transaction)

        if wasLocallyInitiated {
            enqueueStickerSyncMessage(
                operationType: .install,
                packs: [stickerPack.info],
                transaction: transaction,
            )

            storageServiceManager.recordPendingUpdates(installedStickerPackIds: [StickerPackId(packId: stickerPack.packId)])
        }
        return promise
    }

    private func installStickerPackContents(
        stickerPack: StickerPackRecord,
        transaction: DBReadTransaction,
        onlyInstallCover: Bool = false,
    ) -> Promise<Void> {
        // Note: It's safe to kick off downloads of stickers that are already installed.
        var fetches = [Promise<Void>]()
        var needsNotify = false

        // The cover.
        let coverFetch = firstly {
            tryToDownloadAndInstallSticker(
                stickerPack: stickerPack,
                item: stickerPack.cover,
                transaction: transaction,
            )
        }.done { (shouldNotify: Bool) in
            if shouldNotify {
                self.stickersDidChangeEvent.requestNotify()
                needsNotify = false
            }
        }
        fetches.append(coverFetch)

        guard !onlyInstallCover else {
            return Promise.when(fulfilled: fetches)
        }

        // The stickers.
        for item in stickerPack.items {
            fetches.append(
                firstly {
                    tryToDownloadAndInstallSticker(
                        stickerPack: stickerPack,
                        item: item,
                        transaction: transaction,
                    )
                }.done { shouldNotify in
                    if shouldNotify, coverFetch.isSealed {
                        // We should only notify for changes once we've fetched the cover
                        // Some views will assume that an installed pack always has a cover
                        // and faildebug otherwise
                        self.stickersDidChangeEvent.requestNotify()
                        needsNotify = false
                    } else if shouldNotify {
                        needsNotify = true
                    }
                },
            )
        }
        return Promise.when(fulfilled: fetches).ensure {
            if needsNotify {
                self.stickersDidChangeEvent.requestNotify()
            }
        }
    }

    private func tryToDownloadDefaultStickerPacks() -> [Promise<Void>] {
        let autoInstallPromises = tryToDownloadStickerPacks(
            stickerPacks: DefaultStickerPack.packsToAutoInstall,
            installMode: .installIfUnsaved,
        )
        let notAutoInstallPromises = tryToDownloadStickerPacks(
            stickerPacks: DefaultStickerPack.packsToNotAutoInstall,
            installMode: .doNotInstall,
        )

        return autoInstallPromises + notAutoInstallPromises
    }

    public func installedStickers(
        forStickerPack stickerPack: StickerPackRecord,
        verifyExists: Bool,
        transaction: DBReadTransaction,
    ) -> [StickerInfo] {
        var result = [StickerInfo]()
        for stickerInfo in stickerPack.stickerInfos() {
            let uniqueId = StickerManager.uniqueId(for: stickerInfo)
            guard let installedSticker = InstalledStickerRecord.fetch(uniqueId: uniqueId, tx: transaction) else {
                continue
            }
            if verifyExists, self.stickerDataUrl(forInstalledSticker: installedSticker, verifyExists: verifyExists) == nil {
                continue
            }
            result.append(stickerInfo)
        }
        return result
    }

    public func matchingEmojiForInstalledAndFavoritedStickers(
        tx: DBReadTransaction,
    ) -> [StickerInfo: String] {
        var results = [StickerInfo: String]()
        let favoriteRecords = stickerFavoriteStore.downloadedFavoritedStickers(tx: tx)
        for favoriteRecord in favoriteRecords {
            guard let packKey = favoriteRecord.packKey else {
                owsFailDebug("Favorited sticker should always have packKey")
                continue
            }
            let stickerInfo = StickerInfo(packId: favoriteRecord.packId, packKey: packKey, stickerId: favoriteRecord.stickerId)

            if let emojiString = favoriteRecord.emojiString {
                results[stickerInfo] = emojiString
            }
        }

        let installedRecords = failIfThrows { try InstalledStickerRecord.fetchAll(tx.database)
        }

        for installedRecord in installedRecords {
            if let emojiString = installedRecord.emojiString {
                results[installedRecord.info] = emojiString
            }
        }

        return results
    }

    public class func isDefaultStickerPack(packId: Data) -> Bool {
        return DefaultStickerPack.isDefaultStickerPack(packId: packId)
    }

    public func isStickerPackInstalled(stickerPackInfo: StickerPackInfo, transaction: DBReadTransaction) -> Bool {
        guard let pack = fetchStickerPack(stickerPackInfo: stickerPackInfo, transaction: transaction) else {
            return false
        }
        return pack.isInstalled
    }

    // MARK: - Stickers

    public static func stickerType(forContentType contentType: String?) -> StickerType {
        return StickerType.stickerType(forContentType: contentType)
    }

    public func installedStickerMetadata(
        stickerInfo: StickerInfo,
        transaction: DBReadTransaction,
    ) -> (any StickerMetadata)? {
        let uniqueId = StickerManager.uniqueId(for: stickerInfo)
        guard let installedSticker = InstalledStickerRecord.fetch(uniqueId: uniqueId, tx: transaction) else {
            return nil
        }
        return installedStickerMetadata(installedSticker: installedSticker)
    }

    public func installedStickerMetadata(
        installedSticker: InstalledStickerRecord,
    ) -> (any StickerMetadata)? {
        let stickerInfo = installedSticker.info
        let stickerType = StickerType.stickerType(forContentType: installedSticker.contentType)
        guard let stickerDataUrl = stickerDataUrl(forInstalledSticker: installedSticker, verifyExists: true) else {
            return nil
        }

        guard let localKey = installedSticker.localKey, let plaintextLength = installedSticker.plaintextLength else {
            // If an installed sticker has no local key & plaintext length,
            // assume it hasn't been migrated yet and can be accessed as decrypted metadata.
            return DecryptedStickerMetadata(
                stickerInfo: stickerInfo,
                stickerType: stickerType,
                stickerDataUrl: stickerDataUrl,
                emojiString: installedSticker.emojiString,
            )
        }

        return EncryptedStickerMetadata(
            stickerInfo: stickerInfo,
            stickerType: stickerType,
            emojiString: installedSticker.emojiString,
            encryptedStickerDataUrl: stickerDataUrl,
            encryptionKey: localKey,
            plaintextLength: plaintextLength,
        )
    }

    public func favoriteStickerMetadata(
        stickerInfo: StickerInfo,
        transaction: DBReadTransaction,
    ) -> (any StickerMetadata)? {
        guard let favoriteStickerRecord = stickerFavoriteStore.fetchFavoriteSticker(packId: stickerInfo.packId, stickerId: stickerInfo.stickerId, tx: transaction) else {
            return nil
        }
        return favoritedStickerMetadata(favoritedSticker: favoriteStickerRecord, stickerInfo: stickerInfo)
    }

    public func favoritedStickerMetadata(
        favoritedSticker: FavoriteStickerRecord,
        stickerInfo: StickerInfo,
    ) -> EncryptedStickerMetadata? {
        guard let stickerDataUrl = stickerDataUrl(stickerInfo: stickerInfo, contentType: favoritedSticker.contentType, isFavorites: true, verifyExists: true) else {
            return nil
        }

        guard let localKey = favoritedSticker.localKey, let plaintextLength = favoritedSticker.plaintextLength else {
            // If a favorited sticker has no local key & plaintext length,
            // assume it hasn't been downloaded yet.
            return nil
        }

        return EncryptedStickerMetadata(
            stickerInfo: stickerInfo,
            stickerType: StickerType.stickerType(forContentType: favoritedSticker.contentType),
            emojiString: favoritedSticker.emojiString,
            encryptedStickerDataUrl: stickerDataUrl,
            encryptionKey: localKey,
            plaintextLength: plaintextLength,
        )
    }

    public static func uniqueId(for stickerInfo: StickerInfo) -> String {
        return stickerInfo.asKey()
    }

    static func uniqueId(packId: Data, stickerId: UInt32) -> String {
        return StickerInfo.key(packId: packId, stickerId: stickerId)
    }

    private func stickerDataUrl(stickerInfo: StickerInfo, contentType: String?, isFavorites: Bool, verifyExists: Bool) -> URL? {
        let stickerType = StickerType.stickerType(forContentType: contentType)
        return stickerDataUrl(packId: stickerInfo.packId, stickerId: stickerInfo.stickerId, stickerType: stickerType, isFavorites: isFavorites, verifyExists: verifyExists)
    }

    public func stickerDataUrl(forInstalledSticker installedSticker: InstalledStickerRecord, verifyExists: Bool) -> URL? {
        let stickerInfo = installedSticker.info
        let stickerType = StickerType.stickerType(forContentType: installedSticker.contentType)
        return stickerDataUrl(packId: stickerInfo.packId, stickerId: stickerInfo.stickerId, stickerType: stickerType, isFavorites: false, verifyExists: verifyExists)
    }

    private func stickerDataUrl(packId: Data, stickerId: UInt32, stickerType: StickerType, isFavorites: Bool, verifyExists: Bool) -> URL? {
        let uniqueId = Self.uniqueId(packId: packId, stickerId: stickerId)
        var url = isFavorites ? favoritesCacheDirUrl() : cacheDirUrl()
        // Not all stickers are .webp.
        url.appendPathComponent("\(uniqueId).\(stickerType.fileExtension)")
        if verifyExists, !OWSFileSystem.fileOrFolderExists(url: url) {
            return nil
        }
        return url
    }

    public func filePathsForAllInstalledStickers(transaction: DBReadTransaction) -> [String] {
        var filePaths = [String]()
        var cursor = InstalledStickerRecord.fetchCursor(tx: transaction)
        while let installedSticker = cursor.next() {
            if let stickerDataUrl = stickerDataUrl(forInstalledSticker: installedSticker, verifyExists: false) {
                filePaths.append(stickerDataUrl.path)
            }
        }
        return filePaths
    }

    public func isStickerInstalled(stickerInfo: StickerInfo, transaction: DBReadTransaction) -> Bool {
        let installedSticker = fetchInstalledSticker(stickerInfo: stickerInfo, transaction: transaction)
        guard let installedSticker else {
            return false
        }

        return stickerDataUrl(forInstalledSticker: installedSticker, verifyExists: true) != nil
    }

    typealias CleanupCompletion = () -> Void

    func uninstallSticker(stickerInfo: StickerInfo, transaction: DBWriteTransaction) {
        guard let installedSticker = fetchInstalledSticker(stickerInfo: stickerInfo, transaction: transaction) else {
            Logger.info("Skipping uninstall; not installed.")
            return
        }

        installedSticker.delete(tx: transaction)

        removeFromRecentStickers(stickerInfo, transaction: transaction)

        removeStickerFromEmojiMap(installedSticker, tx: transaction)

        guard let stickerDataUrl = self.stickerDataUrl(forInstalledSticker: installedSticker, verifyExists: false) else {
            owsFailDebug("Could not generate sticker data URL.")
            return
        }

        // Cleans up the sticker data on disk. We want to do these deletions
        // after the transaction is complete so that other transactions aren't
        // blocked.
        transaction.addSyncCompletion {
            Task {
                do {
                    try OWSFileSystem.deleteFileIfExists(url: stickerDataUrl)
                } catch {
                    owsFailDebug("Error: \(error)")
                }
            }
        }

        // No need to post stickersOrPacksDidChange; caller will do that.
    }

    public func fetchInstalledSticker(stickerInfo: StickerInfo, transaction: DBReadTransaction) -> InstalledStickerRecord? {
        let uniqueId = StickerManager.uniqueId(for: stickerInfo)
        return InstalledStickerRecord.fetch(uniqueId: uniqueId, tx: transaction)
    }

    public func fetchInstalledSticker(
        packId: Data,
        stickerId: UInt32,
        transaction: DBReadTransaction,
    ) -> InstalledStickerRecord? {
        let uniqueId = StickerInfo.key(packId: packId, stickerId: stickerId)
        return InstalledStickerRecord.fetch(uniqueId: uniqueId, tx: transaction)
    }

    private func generateKeyAndWriteToDisk(
        stickerInfo: StickerInfo,
        stickerData: Data,
        contentType: String?,
        isFavorites: Bool,
    ) throws -> (AttachmentKey, UInt32) {
        let stickerLocalKey = AttachmentKey.generate()
        guard let stickerDataUrl = stickerDataUrl(stickerInfo: stickerInfo, contentType: contentType, isFavorites: isFavorites, verifyExists: false) else {
            throw OWSAssertionError("Could not generate sticker data URL.")
        }

        let (encryptedStickerData, encryptionMetadata) = try Cryptography.encrypt(
            stickerData,
            attachmentKey: stickerLocalKey,
            applyExtraPadding: false,
        )

        try encryptedStickerData.write(to: stickerDataUrl)

        guard let plaintextLength = UInt32(exactly: encryptionMetadata.plaintextLength) else {
            throw OWSAssertionError("Sticker plaintext data too large")
        }
        return (stickerLocalKey, plaintextLength)
    }

    public func installSticker(
        stickerInfo: StickerInfo,
        stickerData: Data,
        contentType: String?,
        emojiString: String?,
    ) async -> Bool {
        return await installStickerOperationQueue.runWithoutTaskCancellationHandler(forKey: stickerInfo.asKey()) {
            let oldInstalledSticker = db.read { tx in
                fetchInstalledSticker(stickerInfo: stickerInfo, transaction: tx)
            }

            if
                let oldInstalledSticker,
                stickerDataUrl(forInstalledSticker: oldInstalledSticker, verifyExists: true) != nil
            {
                // Already installed, stored in DB and on-disk.
                return false
            }

            if let oldInstalledSticker {
                // If we have an old sticker record, but no file on-disk, remove the record
                // to make sure we always match the local key between the file on disk and DB.
                Logger.warn("Replacing installed sticker record with missing file.")
                await db.awaitableWrite { tx in
                    oldInstalledSticker.delete(tx: tx)
                }
            }

            let stickerLocalKey: AttachmentKey
            let plaintextLength: UInt32
            do {
                (stickerLocalKey, plaintextLength) = try generateKeyAndWriteToDisk(
                    stickerInfo: stickerInfo,
                    stickerData: stickerData,
                    contentType: contentType,
                    isFavorites: false,
                )
            } catch {
                Logger.warn("Failed to write sticker to disk: \(error)")
                return false
            }

            var installedSticker = InstalledStickerRecord(
                info: stickerInfo,
                contentType: contentType,
                emojiString: emojiString,
                localKey: stickerLocalKey.combinedKey,
                plaintextLength: plaintextLength,
            )

            return await db.awaitableWrite { transaction -> Bool in
                // Pack may have been uninstalled in the meantime.
                // The only time we want to continue installing a sticker from an uninstalled pack is
                // if we show it in the ManageStickersVC and its the cover.
                let stickerPack = fetchStickerPack(stickerPackId: stickerInfo.packId, transaction: transaction)
                guard
                    let stickerPack,
                    stickerPack.isInstalled || (stickerPack.isVisible() && stickerPack.coverInfo == stickerInfo)
                else {
                    Logger.warn("Skipping install of sticker for packs that has since been uninstalled")
                    transaction.addSyncCompletion {
                        if
                            let stickerDataUrl = self.stickerDataUrl(
                                stickerInfo: stickerInfo,
                                contentType: contentType,
                                isFavorites: false,
                                verifyExists: false,
                            )
                        {
                            try? OWSFileSystem.deleteFileIfExists(url: stickerDataUrl)
                        }
                    }
                    return false
                }

                installedSticker.insert(tx: transaction)

                // For every attachment referencing this sticker, we can now enqueue a "download"
                // that's really just a local file clone, from the newly installed sticker.
                let attachmentIds = attachmentStore.allAttachmentIdsForSticker(
                    stickerInfo,
                    tx: transaction,
                )
                attachmentIds.forEach { attachmentId in
                    attachmentDownloadStore.enqueueDownloadOfAttachment(
                        withId: attachmentId,
                        // source is irrelevant with localClone priority
                        source: .transitTier,
                        priority: .localClone,
                        tx: transaction,
                    )
                }
                addStickerToEmojiMap(installedSticker, tx: transaction)
                return true
            }
        }
    }

    private func tryToDownloadAndInstallSticker(
        stickerPack: StickerPackRecord,
        item: StickerPackItem,
        transaction: DBReadTransaction,
    ) -> Promise<Bool> {
        let stickerInfo: StickerInfo = item.stickerInfoWith(stickerPack: stickerPack)
        let emojiString = item.emojiString

        guard !self.isStickerInstalled(stickerInfo: stickerInfo, transaction: transaction) else {
            // Skipping redundant sticker install.
            return .value(false)
        }

        return Promise.wrapAsync { [stickerDownloader] in
            let stickerData = try await stickerDownloader.downloadSticker(stickerInfo: stickerInfo)
            return await self.installSticker(
                stickerInfo: stickerInfo,
                stickerData: stickerData,
                contentType: item.contentType,
                emojiString: emojiString,
            )
        }
    }

    // MARK: - Emoji

    static func allEmoji(in emojiString: String) -> LazyFilterSequence<LazySequence<String>.Elements> {
        return emojiString.lazy.filter { $0.unicodeScalars.containsOnlyEmoji() }
    }

    static func firstEmoji(in emojiString: String) -> String? {
        return allEmoji(in: emojiString).first.map(String.init)
    }

    private func addStickerToEmojiMap(_ installedSticker: InstalledStickerRecord, tx: DBWriteTransaction) {
        guard let emojiString = installedSticker.emojiString else {
            return
        }
        let stickerId = installedSticker.uniqueId
        for emoji in Self.allEmoji(in: emojiString) {
            emojiMapStore.prependToOrderedUniqueArray(key: String(emoji), value: stickerId, tx: tx)
        }
    }

    private func removeStickerFromEmojiMap(_ installedSticker: InstalledStickerRecord, tx: DBWriteTransaction) {
        guard let emojiString = installedSticker.emojiString else {
            return
        }
        let stickerId = installedSticker.uniqueId
        for emoji in Self.allEmoji(in: emojiString) {
            emojiMapStore.removeFromOrderedUniqueArray(key: String(emoji), value: stickerId, tx: tx)
        }
    }

    public static func suggestedStickerEmoji(chatBoxText: String) -> Character? {
        // We must have a Character, we must have no other Characters, and it must
        // contain only emoji.
        guard
            let firstCharacter = chatBoxText.first,
            chatBoxText.dropFirst().isEmpty,
            firstCharacter.unicodeScalars.containsOnlyEmoji()
        else {
            return nil
        }
        return firstCharacter
    }

    public func suggestedStickers(for emoji: Character, tx: DBReadTransaction) -> [InstalledStickerRecord] {
        let stickerIds = emojiMapStore.orderedUniqueArray(forKey: String(emoji), tx: tx)
        return stickerIds.compactMap { stickerId in
            guard let installedSticker = InstalledStickerRecord.fetch(uniqueId: stickerId, tx: tx) else {
                owsFailDebug("Missing installed sticker.")
                return nil
            }
            return installedSticker
        }
    }

    // MARK: - Known Sticker Packs

    public struct DatedStickerPackInfo {
        public let timestamp: UInt64
        public let info: StickerPackInfo
    }

    public func knownStickerPacksFromMessages(transaction: DBReadTransaction) -> [DatedStickerPackInfo] {
        do {
            return attachmentStore
                .oldestStickerPackReferences(tx: transaction)
                .compactMap { stickerReferenceMetadata in
                    // Join to the message so we can get the sticker pack key.
                    guard
                        let interaction = interactionStore
                            .fetchInteraction(
                                rowId: stickerReferenceMetadata.messageRowId,
                                tx: transaction,
                            ),
                        let messageSticker = (interaction as? TSMessage)?.messageSticker
                    else {
                        owsFailDebug("Missing message for sticker")
                        return nil
                    }
                    return DatedStickerPackInfo(
                        timestamp: stickerReferenceMetadata.receivedAtTimestamp,
                        info: StickerPackInfo(
                            packId: messageSticker.packId,
                            packKey: messageSticker.packKey,
                        ),
                    )
                }
        }
    }

    public func mapDatedStickerPacks(stickerPacks: [StickerPackRecord]) -> [DatedStickerPackInfo] {
        return stickerPacks.map {
            DatedStickerPackInfo(timestamp: $0.dateCreated.ows_millisecondsSince1970, info: $0.info)
        }
    }

    private func tryToDownloadStickerPacks(
        stickerPacks: [StickerPackInfo],
        installMode: InstallMode,
    ) -> [Promise<Void>] {
        var stickerPacksToDownload = [StickerPackInfo]()
        db.read { transaction in
            for stickerPackInfo in stickerPacks {
                if !isStickerPackSaved(stickerPackInfo: stickerPackInfo, transaction: transaction) {
                    stickerPacksToDownload.append(stickerPackInfo)
                }
            }
        }

        return stickerPacksToDownload.map { stickerPackInfo -> Promise<Void> in
            tryToDownloadAndSaveStickerPack(
                stickerPackInfo: stickerPackInfo,
                installMode: installMode,
                wasLocallyInitiated: true,
            )
        }
    }

    // MARK: - Missing Packs

    // Track which sticker packs downloads have failed permanently.
    private var missingStickerPacks = Set<String>()

    public func markStickerPackAsMissing(stickerPackInfo: StickerPackInfo) {
        DispatchQueue.main.async {
            self.missingStickerPacks.insert(stickerPackInfo.asKey)
        }
    }

    public func isStickerPackMissing(stickerPackInfo: StickerPackInfo) -> Bool {
        AssertIsOnMainThread()

        return missingStickerPacks.contains(stickerPackInfo.asKey)
    }

    // MARK: - Recents

    private static var kRecentStickersKey: String { "recentStickers" }
    private static let kRecentStickersMaxCount: Int = 25

    public func stickerWasSent(_ stickerInfo: StickerInfo, transaction: DBWriteTransaction) {
        guard isStickerInstalled(stickerInfo: stickerInfo, transaction: transaction) else {
            return
        }
        store.prependToOrderedUniqueArray(
            key: Self.kRecentStickersKey,
            value: stickerInfo.asKey(),
            maxCount: Self.kRecentStickersMaxCount,
            tx: transaction,
        )
        transaction.addSyncCompletion {
            NotificationCenter.default.postOnMainThread(name: Self.recentStickersDidChange, object: nil)
        }
    }

    public func removeAllRecentStickers(
        transaction: DBWriteTransaction,
    ) {
        store.removeValue(forKey: Self.kRecentStickersKey, tx: transaction)
        transaction.addSyncCompletion {
            NotificationCenter.default.postOnMainThread(name: Self.recentStickersDidChange, object: nil)
        }
    }

    public func removeFromRecentStickers(
        _ stickerInfo: StickerInfo,
        transaction: DBWriteTransaction,
    ) {
        store.removeFromOrderedUniqueArray(key: Self.kRecentStickersKey, value: stickerInfo.asKey(), tx: transaction)
        transaction.addSyncCompletion {
            NotificationCenter.default.postOnMainThread(name: Self.recentStickersDidChange, object: nil)
        }
    }

    // Returned in descending order of recency.
    //
    // Only returns installed stickers.
    public func recentStickers(transaction: DBReadTransaction) -> [StickerInfo] {
        let keys = store.orderedUniqueArray(forKey: Self.kRecentStickersKey, tx: transaction)
        var result = [StickerInfo]()
        for key in keys {
            guard let installedSticker = InstalledStickerRecord.fetch(uniqueId: key, tx: transaction) else {
                owsFailDebug("Couldn't fetch sticker")
                continue
            }
            guard nil != self.stickerDataUrl(forInstalledSticker: installedSticker, verifyExists: true) else {
                owsFailDebug("Missing sticker data for installed sticker.")
                continue
            }
            result.append(installedSticker.info)
        }
        return result
    }

    // MARK: - Misc.

    // URL might be a sticker or a sticker pack manifest.
    public class func decrypt(at url: URL, packKey: Data) throws -> Data {
        guard packKey.count == packKeyLength else {
            owsFailDebug("Invalid pack key length: \(packKey.count).")
            throw StickerError.invalidInput
        }
        let attachmentKey = failIfThrows {
            let stickerKeyLength = 64
            let stickerKey = try hkdf(outputLength: stickerKeyLength, inputKeyMaterial: packKey, salt: [], info: Data("Sticker Pack".utf8))
            return try AttachmentKey(combinedKey: stickerKey)
        }

        let plaintext = try Cryptography.decryptFile(
            at: url,
            metadata: DecryptionMetadata(key: attachmentKey),
        )
        return plaintext
    }

    private func ensureAllStickerDownloadsAsync(tx: DBReadTransaction) -> [Promise<Void>] {
        return allVisibleStickerPacks(transaction: tx).map { stickerPack -> Promise<Void> in
            ensureDownloads(forStickerPack: stickerPack, transaction: tx)
        }
    }

    public func ensureDownloadsAsync(forStickerPack stickerPack: StickerPackRecord) -> Promise<Void> {
        let (promise, future) = Promise<Void>.pending()
        DispatchQueue.global().async {
            self.db.read { transaction in
                _ = firstly {
                    self.ensureDownloads(forStickerPack: stickerPack, transaction: transaction)
                }.done {
                    future.resolve()
                }.catch { error in
                    future.reject(error)
                }
            }
        }
        return promise
    }

    @discardableResult
    private func ensureDownloads(forStickerPack stickerPack: StickerPackRecord, transaction: DBReadTransaction) -> Promise<Void> {
        // TODO: As an optimization, we could flag packs as "complete" if we know all
        // of their stickers are installed.

        // Install the covers for available sticker packs.
        let onlyInstallCover = !stickerPack.isInstalled
        return installStickerPackContents(stickerPack: stickerPack, transaction: transaction, onlyInstallCover: onlyInstallCover)
    }

    public func hasOrphanedData(tx: DBReadTransaction) -> Bool {
        let (packsToRemove, stickersToRemove) = fetchOrphanedPacksAndStickers(tx: tx)
        return !packsToRemove.isEmpty || !stickersToRemove.isEmpty
    }

    public func cleanUpOrphanedData(tx: DBWriteTransaction) {
        // We re-compute the orphaned packs within the write transaction. It's
        // possible that a new pack was being saved during the read transaction,
        // and it's possible that an orphaned pack is no longer orphaned. Most of
        // the time we don't expect to have any orphans, so the 2x performance
        // overhead shouldn't matter. If we don't have any orphans by the time we
        // reach this point, the code will do the correct thing (which is nothing).
        let (packsToRemove, stickersToRemove) = fetchOrphanedPacksAndStickers(tx: tx)

        for stickerPack in packsToRemove {
            owsFailDebug("Removing orphan pack")
            stickerPack.delete(tx: tx)
        }

        if !stickersToRemove.isEmpty {
            Logger.warn("Removing \(stickersToRemove.count) orphan stickers.")
        }
        for sticker in stickersToRemove {
            uninstallSticker(stickerInfo: sticker.info, transaction: tx)
        }
    }

    private func fetchOrphanedPacksAndStickers(tx: DBReadTransaction) -> ([StickerPackRecord], [InstalledStickerRecord]) {
        var stickerPacks = [String: StickerPackRecord]()
        var packsToRemove = [StickerPackRecord]()

        for stickerPack in StickerPackRecord.fetchAll(tx: tx) {
            // Installed, default, and hidden packs should never be deleted.
            if stickerPack.isInstalled || Self.isDefaultStickerPack(packId: stickerPack.info.packId) || stickerPack.isHidden {
                stickerPacks[stickerPack.info.asKey] = stickerPack
            } else if stickerPack.uninstalledAt > 0 {
                // In storage service, will be removed by InstalledStickerPackExpirationJob
                continue
            } else if stickerPack.unhiddenAt > 0 {
                // In storage service, will be removed by HiddenStickerPackExpirationJob
                continue
            } else {
                packsToRemove.append(stickerPack)
            }
        }

        var stickersToRemove = [InstalledStickerRecord]()
        var cursor = InstalledStickerRecord.fetchCursor(tx: tx)
        while let sticker = cursor.next() {
            let shouldKeepSticker: Bool = {
                guard let stickerPack = stickerPacks[sticker.info.packInfo.asKey] else {
                    return false
                }
                // While we keep the hidden pack, we can delete its stickers
                if stickerPack.isHidden {
                    return false
                }
                return stickerPack.isInstalled || stickerPack.coverInfo == sticker.info
            }()
            if !shouldKeepSticker {
                stickersToRemove.append(sticker)
            }
        }

        return (packsToRemove, stickersToRemove)
    }

    // MARK: - Sync Messages

    private func enqueueStickerSyncMessage(
        operationType: StickerPackOperationType,
        packs: [StickerPackInfo],
        transaction: DBWriteTransaction,
    ) {
        guard let registeredState = try? tsAccountManager.registeredState(tx: transaction) else {
            return
        }
        let thread = TSContactThread.getOrCreateThread(
            withContactAddress: registeredState.localIdentifiers.aciAddress,
            transaction: transaction,
        )
        let message = StickerPackSyncMessage(
            localThread: thread,
            packs: packs,
            operationType: operationType,
            tx: transaction,
        )
        // The sync message doesn't include the actual stickers on it as attachments.
        let preparedMessage = PreparedOutgoingMessage.preprepared(
            transientMessageWithoutAttachments: message,
        )
        messageSenderJobQueue.add(message: preparedMessage, transaction: transaction)
    }

    public func syncAllInstalledPacks(transaction: DBWriteTransaction) {
        guard tsAccountManager.registrationState(tx: transaction).isRegistered else {
            return
        }

        let stickerPackInfos = installedStickerPacks(transaction: transaction).map { $0.info }
        guard stickerPackInfos.count > 0 else {
            return
        }

        enqueueStickerSyncMessage(
            operationType: .install,
            packs: stickerPackInfos,
            transaction: transaction,
        )
    }

    public func processIncomingStickerPackOperation(
        _ proto: SSKProtoSyncMessageStickerPackOperation,
        transaction: DBWriteTransaction,
    ) {
        let packID: Data = proto.packID
        let packKey: Data = proto.packKey
        guard let stickerPackInfo = StickerPackInfo.parse(packId: packID, packKey: packKey) else {
            owsFailDebug("Invalid pack info.")
            return
        }

        guard let type = proto.type else {
            owsFailDebug("Pack operation missing type.")
            return
        }
        switch type {
        case .install:
            _ = tryToDownloadAndSaveStickerPack(
                stickerPackInfo: stickerPackInfo,
                installMode: .install,
                wasLocallyInitiated: false,
            )
        case .remove:
            uninstallStickerPack(stickerPackInfo: stickerPackInfo, wasLocallyInitiated: false, transaction: transaction)
        @unknown default:
            owsFailDebug("Unknown type.")
            return
        }
    }

    // MARK: - Favorites

    private let downloadPendingFavoritedStickersTaskQueue = SerialTaskQueue()
    private let isFavoritedStickersDownloadPending = AtomicBool(false, lock: .init())

#if TESTABLE_BUILD
    /// Waits until every favorites sweep scheduled so far has finished. Visible for testing.
    func waitForScheduledFavoritedStickerDownloads() async {
        _ = try? await downloadPendingFavoritedStickersTaskQueue.enqueue {}.value
    }

    /// Runs the queued sticker pack downloads. Visible for testing.
    func runQueuedStickerPackDownloads() async throws {
        try await queueLoader.loadAndRunTasks()
    }
#endif

    /// Uses a SerialTaskQueue to coalesce multiple calls to downloadPendingFavoritedStickers().
    public func scheduleDownloadPendingFavoritedStickers() {
        guard isFavoritedStickersDownloadPending.tryToSetFlag() else {
            return
        }

        _ = downloadPendingFavoritedStickersTaskQueue.enqueue { [self] in
            // we can't guarantee that new rows will be added in time to be picked
            // up by the search in downloadPendingFavoritedStickers(), so set
            // the pending flag to false before we run it. At worst this will run
            // one more sweep to pick up stragglers.
            isFavoritedStickersDownloadPending.set(false)
            await downloadPendingFavoritedStickers()
        }
    }

    /// Checks for records in the FavoriteStickerRecord table that have a nil localKey or plaintext,
    /// indicating they have been favorited but not yet downloaded, and tries to download them,
    /// encrypt the sticker bytes locally, and write the encrypted data to disk while storing the localKey
    /// in the FavoriteStickerRecord entry.
    private func downloadPendingFavoritedStickers() async {
        let undownloadedFavoritedStickers = db.read { tx in
            stickerFavoriteStore.undownloadedFavoritedStickers(tx: tx)
        }

        let undownloadedByPackId: [Data: [FavoriteStickerRecord]] = Dictionary(
            grouping: undownloadedFavoritedStickers,
            by: \.packId,
        )

        for (packId, records) in undownloadedByPackId {
            guard let packKey = records.first?.packKey else { continue }
            let stickerPackInfo = StickerPackInfo(packId: packId, packKey: packKey)
            let stickerPack: StickerPackRecord
            do {
                stickerPack = try await stickerDownloader.downloadStickerPack(stickerPackInfo: stickerPackInfo)
            } catch {
                Logger.error("Failed to fetch manifest for favorited sticker pack: \(error)")
                continue
            }

            for stickerRecord in records {
                let stickerItem = stickerPack.item(forStickerId: stickerRecord.stickerId)
                let stickerInfo = StickerInfo(
                    packId: stickerRecord.packId,
                    packKey: packKey,
                    stickerId: stickerRecord.stickerId,
                )

                let stickerData: Data
                do {
                    stickerData = try await stickerDownloader.downloadSticker(stickerInfo: stickerInfo)
                } catch {
                    Logger.error("Failed to download sticker: \(error)")
                    continue
                }

                let stickerType = StickerType.stickerType(forContentType: stickerItem?.contentType)
                let stickerMetadata = TransientStickerMetadata(
                    stickerInfo: stickerInfo,
                    stickerType: stickerType,
                    emojiString: stickerItem?.emojiString,
                    stickerData: stickerData,
                )
                do {
                    try await updateExistingFavoriteRecordWithData(stickerMetadata: stickerMetadata)
                } catch {
                    Logger.error("Failed to add sticker to favorites: \(error)")
                    continue
                }
            }
        }

        NotificationCenter.default.postOnMainThread(name: Self.favoriteStickersDidChange, object: nil)
    }

    private func updateExistingFavoriteRecordWithData(stickerMetadata: any StickerMetadata) async throws {
        let stickerInfo = stickerMetadata.stickerInfo

        return try await favoriteStickerOperationQueue.runWithThrowingTask(
            forKey: stickerMetadata.stickerInfo.asKey(),
        ) {
            let existingRecord = db.read { tx in
                stickerFavoriteStore.fetchFavoriteSticker(packId: stickerInfo.packId, stickerId: stickerInfo.stickerId, tx: tx)
            }

            guard let existingRecord, existingRecord.localKey == nil else {
                // sticker has since been unfavorited or downloaded.
                return
            }

            let emojiString = stickerMetadata.emojiString
            let contentType = stickerMetadata.mimeType

            let (stickerLocalKey, plaintextLength) = try generateKeyAndWriteToDisk(
                stickerInfo: stickerInfo,
                stickerData: try stickerMetadata.readStickerData(),
                contentType: contentType,
                isFavorites: true,
            )

            await db.awaitableWrite { tx in
                stickerFavoriteStore.updateDownloadedStickerRecord(
                    stickerInfo: stickerInfo,
                    contentType: contentType,
                    emojiString: emojiString,
                    localKey: stickerLocalKey.combinedKey,
                    plaintextLength: plaintextLength,
                    tx: tx,
                )
            }
        }
    }

    public func deleteRemoteUnfavoritedStickerFile(packId: Data, stickerId: UInt32, contentType: String?) async throws {
        let key = StickerInfo.key(packId: packId, stickerId: stickerId)
        return try await favoriteStickerOperationQueue.runWithThrowingTask(forKey: key) {
            let existingRecord = db.read { tx in
                stickerFavoriteStore.fetchFavoriteSticker(packId: packId, stickerId: stickerId, tx: tx)
            }

            guard existingRecord == nil else {
                // Sticker has since been re-favorited.
                return
            }

            guard
                let stickerDataUrl = self.stickerDataUrl(
                    packId: packId,
                    stickerId: stickerId,
                    stickerType: StickerType.stickerType(forContentType: contentType),
                    isFavorites: true,
                    verifyExists: true,
                )
            else {
                // File already deleted.
                return
            }

            do {
                try OWSFileSystem.deleteFileIfExists(url: stickerDataUrl)
            } catch {
                owsFailDebug("Error: \(error)")
            }
        }
    }

    public func addFavoritesStickerPlaceholder(
        stickerInfo: StickerInfo,
        favoritedAtTimestamp: UInt64,
        existingRecord: FavoriteStickerRecord?,
        tx: DBWriteTransaction,
    ) {
        stickerFavoriteStore.addStickerToFavorites(
            stickerInfo: stickerInfo,
            contentType: existingRecord?.contentType ?? nil,
            emojiString: existingRecord?.emojiString ?? nil,
            localKey: existingRecord?.localKey ?? nil,
            plaintextLength: existingRecord?.plaintextLength ?? nil,
            favoritedAtTimestamp: favoritedAtTimestamp,
            tx: tx,
        )
    }

    public func addHiddenPack(
        packInfo: StickerPackInfo,
        tx: DBWriteTransaction,
    ) {
        if let existingPack = fetchStickerPack(stickerPackInfo: packInfo, transaction: tx) {
            if !existingPack.isHidden {
                hideStickerPack(packInfo: packInfo, wasLocallyInitiated: false, transaction: tx)
            }
        } else {
            var hiddenStub = StickerPackRecord.hiddenStub(info: packInfo)
            hiddenStub.insert(tx: tx)
        }
    }

    /// Adds a placeholder database entry to the favorites stickers table.
    public func mergeFavoriteStickerFromStorageServiceAndCheckNeedsUpdate(
        packID: Data,
        storageServiceRecord: StorageServiceProtoFavoriteStickerRecord,
        tx: DBWriteTransaction,
    ) -> Bool {
        let existingRecord = stickerFavoriteStore.fetchRecord(
            packId: packID,
            stickerId: storageServiceRecord.stickerID,
            tx: tx,
        )

        if storageServiceRecord.favoritedAtTimestamp > 0 {
            guard let packKey = storageServiceRecord.packKey else {
                // All favorited records should have a packKey. Its an invalid record
                // otherwise and we should remove it.
                return true
            }

            if
                let existingRecord,
                existingRecord.nonNilTimestamp() >= storageServiceRecord.favoritedAtTimestamp
            {
                // Storage service record is older than our current database record.
                // No DB change but storage service needs an update our record is more recent.
                return existingRecord.nonNilTimestamp() != storageServiceRecord.favoritedAtTimestamp
            }

            let stickerInfo = StickerInfo(packId: packID, packKey: packKey, stickerId: storageServiceRecord.stickerID)

            addFavoritesStickerPlaceholder(
                stickerInfo: stickerInfo,
                favoritedAtTimestamp: storageServiceRecord.favoritedAtTimestamp,
                existingRecord: existingRecord,
                tx: tx,
            )

            let unfavoritedStickerRecords = stickerFavoriteStore.unfavoriteNewestOverStickerLimit(unfavoritedAt: Int64(clamping: dateProvider().ows_millisecondsSince1970), tx: tx)

            tx.addSyncCompletion {
                self.scheduleDownloadPendingFavoritedStickers()

                guard !unfavoritedStickerRecords.isEmpty else {
                    return
                }

                self.storageServiceManager.recordPendingUpdates(
                    favoriteStickerIds: unfavoritedStickerRecords.map { FavoriteStickerId(packId: $0.packId, stickerId: $0.stickerId) },
                )

                Task {
                    for unfavoritedRecord in unfavoritedStickerRecords {
                        do {
                            try await self.deleteRemoteUnfavoritedStickerFile(
                                packId: unfavoritedRecord.packId,
                                stickerId: unfavoritedRecord.stickerId,
                                contentType: unfavoritedRecord.contentType,
                            )
                        } catch {
                            Logger.error("error deleting unfavorited sticker file \(error)")
                        }
                    }
                }
            }
        } else if storageServiceRecord.deletedAtTimestamp > 0 {
            if
                let existingRecord,
                existingRecord.nonNilTimestamp() >= storageServiceRecord.deletedAtTimestamp
            {
                // Storage service record is older than our current database record.
                // No DB change but storage service needs an update our record is more recent.
                return existingRecord.nonNilTimestamp() != storageServiceRecord.deletedAtTimestamp
            }
            stickerFavoriteStore.removeStickerFromFavoritesOrUpdateUnfavoritedAt(
                packId: packID,
                stickerId: storageServiceRecord.stickerID,
                unfavoritedAtTimestamp: Int64(clamping: storageServiceRecord.deletedAtTimestamp),
                tx: tx,
            )

            tx.addSyncCompletion {
                Task {
                    // This is a best-effort cleanup after we unfavorite, but OWSOrphanDataCleaner will also
                    // periodically check for these files and delete them.
                    // If there's no existing record, then this was already unfavorited and shouldn't need a cleanup.
                    // nil content type is ok in that case.
                    do {
                        try await self.deleteRemoteUnfavoritedStickerFile(packId: packID, stickerId: storageServiceRecord.stickerID, contentType: existingRecord?.contentType)
                    } catch {
                        owsFailDebug("error deleting unfavorited sticker file \(error)")
                    }
                }
                NotificationCenter.default.postOnMainThread(name: Self.favoriteStickersDidChange, object: nil)
            }
        } else {
            owsFailDebug("missing favoritedAtTimestamp or deletedAtTimestamp on favorite sticker storage service record")
        }
        return false
    }

    public func mergeInstalledStickerPackFromStorageServiceAndCheckNeedsUpdate(
        packId: Data,
        storageServiceRecord: StorageServiceProtoInstalledStickerPackRecord,
        tx: DBWriteTransaction,
    ) -> Bool {

        let existingRecord = fetchStickerPack(stickerPackId: packId, transaction: tx)

        if storageServiceRecord.deletedAtTimestamp == 0 {
            guard
                let stickerPackInfo = StickerPackInfo.parse(packId: packId, packKey: storageServiceRecord.packKey)
            else {
                Logger.info("Invalid remote sticker pack info, updating.")
                return true
            }

            let position = Int64(storageServiceRecord.position)

            if var existingRecord, existingRecord.isInstalled {
                // Existing installed record, update position
                if existingRecord.sortOrder != position {
                    existingRecord.updateWith(sortOrder: position, tx: tx)
                    tx.addSyncCompletion {
                        self.packsDidChangeEvent.requestNotify()
                    }
                }
                return false
            }

            if let existingRecord, !existingRecord.isStub {
                // Existing local record, but uninstalled. Can avoid redownloading the manifest
                // since we have it already. Matches the behavior of .install in [upsertStickerPack]
                let promise = markSavedStickerPackAsInstalled(
                    stickerPack: existingRecord,
                    wasLocallyInitiated: false,
                    sortOrder: position,
                    transaction: tx,
                )
                tx.addSyncCompletion {
                    _ = promise.ensure {
                        self.packsDidChangeEvent.requestNotify()
                    }
                }
                return false
            }

            // No valid local record (missing, tombstone, or hidden), queue for installation
            stickerPackDownloadStore.enqueue(
                packId: stickerPackInfo.packId,
                packKey: stickerPackInfo.packKey,
                sortOrder: position,
                wasLocallyInitiated: false,
                tx: tx,
            )
            tx.addSyncCompletion {
                self.downloadPendingStickerPacks()
            }
        } else {
            if
                let existingRecord,
                existingRecord.uninstalledAt >= storageServiceRecord.deletedAtTimestamp
            {
                // Existing uninstalled record, update remote with uninstalled time
                return existingRecord.uninstalledAt != storageServiceRecord.deletedAtTimestamp
            }

            let uninstalledAt = Int64(clamping: storageServiceRecord.deletedAtTimestamp)
            if let existingRecord, existingRecord.isInstalled {
                // Existing installed record, uninstall
                uninstallStickerPack(
                    stickerPackInfo: existingRecord.info,
                    wasLocallyInitiated: false,
                    uninstalledAt: storageServiceRecord.deletedAtTimestamp,
                    transaction: tx,
                )
            } else if var existingRecord {
                // Existing uninstalled record, update local with uninstalled time
                existingRecord.updateWith(uninstalledAt: storageServiceRecord.deletedAtTimestamp, tx: tx)
            } else {
                // No local record, add uninstalled tombstone
                var tombstone = StickerPackRecord.tombstone(packId: packId, uninstalledAt: uninstalledAt)
                tombstone.insert(tx: tx)
            }
        }
        return false
    }

    public func mergeHiddenStickerPackFromStorageServiceAndCheckNeedsUpdate(
        packId: Data,
        storageServiceRecord: StorageServiceProtoHiddenStickerPackRecord,
        tx: DBWriteTransaction,
    ) -> Bool {
        let existingRecord = fetchStickerPack(stickerPackId: packId, transaction: tx)

        if storageServiceRecord.unhiddenAtTimestamp == 0 { // Hidden sticker pack
            guard
                let stickerPackInfo = StickerPackInfo.parse(packId: packId, packKey: storageServiceRecord.packKey)
            else {
                Logger.info("Invalid remote hidden sticker pack info, updating.")
                return true
            }

            guard !DefaultStickerPack.isDefaultStickerPack(packId: packId) else {
                Logger.warn("Remote hidden record for a default sticker pack, updating.")
                return true
            }

            if let existingRecord, existingRecord.isHidden {
                // Local record exists and is hidden. Do nothing, no need to update.
                return false
            } else {
                // Local record either exists and is not hidden or does not exist. Hide it.
                hideStickerPack(packInfo: stickerPackInfo, wasLocallyInitiated: false, transaction: tx)
            }
        } else { // Unhidden sticker pack
            if
                let existingRecord,
                !existingRecord.isHidden,
                existingRecord.unhiddenAt >= storageServiceRecord.unhiddenAtTimestamp
            {
                // Local unhidden record exists, only update if unhiddenAt time is newer
                return existingRecord.unhiddenAt != storageServiceRecord.unhiddenAtTimestamp
            }

            let unhiddenAt = storageServiceRecord.unhiddenAtTimestamp
            if let existingRecord, existingRecord.isHidden {
                // Local hidden record, should replace with an unhidden tombstone. As is, the only way to unhide a record is to install it, but that
                // will happens separately in [mergeInstalledStickerPackFromStorageServiceAndCheckNeedsUpdate]. The only thing this function needs
                // to do is set the unhiddenAt time (and uninstalledAt time if it exists) and clear the pack key, per storage service specification.
                existingRecord.delete(tx: tx)
                var tombstone = StickerPackRecord.tombstone(
                    packId: packId,
                    uninstalledAt: existingRecord.uninstalledAt,
                    unhiddenAt: Int64(clamping: unhiddenAt),
                )
                tombstone.insert(tx: tx)
                tx.addSyncCompletion {
                    self.packsDidChangeEvent.requestNotify()
                }
            } else if var existingRecord {
                // Local non-hidden record, update local with unhidden time
                existingRecord.updateWith(unhiddenAt: unhiddenAt, tx: tx)
            } else {
                // No local record, add unhidden tombstone
                var tombstone = StickerPackRecord.tombstone(packId: packId, uninstalledAt: 0, unhiddenAt: Int64(clamping: unhiddenAt))
                tombstone.insert(tx: tx)
            }
        }
        return false
    }

    /// Checks if a db record exists on disk for a favorited (or unfavorited) sticker. If it does, this will reuse the key and other data.
    /// Otherwise, it will re-generate an AttachmentKey and encrypt the bytes into the Favorites/ directory.
    public func addStickerToFavorites(
        stickerMetadata: any StickerMetadata,
    ) async throws {
        let stickerInfo = stickerMetadata.stickerInfo

        return try await favoriteStickerOperationQueue.runWithThrowingTask(forKey: stickerInfo.asKey()) {
            let (isAlreadyFavorited, stickerCount) = db.read { tx in
                let isFavorited = stickerFavoriteStore.isFavoritedSticker(stickerInfo: stickerInfo, tx: tx)
                let stickerCount = stickerFavoriteStore.stickerFavoriteCount(tx: tx)
                return (isFavorited, stickerCount)
            }

            guard !isAlreadyFavorited else {
                return
            }

            guard stickerCount < Self.maxStickerFavorites else {
                throw StickerFavoriteError.limitReached
            }

            let emojiString = stickerMetadata.emojiString
            let contentType = stickerMetadata.mimeType

            let (stickerLocalKey, plaintextLength) = try generateKeyAndWriteToDisk(
                stickerInfo: stickerInfo,
                stickerData: try stickerMetadata.readStickerData(),
                contentType: contentType,
                isFavorites: true,
            )

            await db.awaitableWrite { tx in
                stickerFavoriteStore.addStickerToFavorites(
                    stickerInfo: stickerInfo,
                    contentType: contentType,
                    emojiString: emojiString,
                    localKey: stickerLocalKey.combinedKey,
                    plaintextLength: plaintextLength,
                    favoritedAtTimestamp: dateProvider().ows_millisecondsSince1970,
                    tx: tx,
                )
            }

            let favoriteStickerId = FavoriteStickerId(packId: stickerInfo.packId, stickerId: stickerInfo.stickerId)
            storageServiceManager.recordPendingUpdates(favoriteStickerIds: [favoriteStickerId])

            NotificationCenter.default.postOnMainThread(name: Self.favoriteStickersDidChange, object: nil)
        }
    }

    public func removeStickerFromFavorites(
        stickerInfo: StickerInfo,
    ) async {
        return await favoriteStickerOperationQueue.runWithoutTaskCancellationHandler(forKey: stickerInfo.asKey()) {
            let removedFavorite = db.read { tx in
                stickerFavoriteStore.fetchFavoriteSticker(packId: stickerInfo.packId, stickerId: stickerInfo.stickerId, tx: tx)
            }

            guard let removedFavorite else {
                Logger.info("Skipping favorite removal; not favorited.")
                return
            }

            await db.awaitableWrite { tx in
                stickerFavoriteStore.removeStickerFromFavoritesOrUpdateUnfavoritedAt(
                    packId: stickerInfo.packId,
                    stickerId: stickerInfo.stickerId,
                    unfavoritedAtTimestamp: Int64(clamping: dateProvider().ows_millisecondsSince1970),
                    tx: tx,
                )
            }

            let favoriteStickerId = FavoriteStickerId(packId: stickerInfo.packId, stickerId: stickerInfo.stickerId)
            storageServiceManager.recordPendingUpdates(favoriteStickerIds: [favoriteStickerId])

            NotificationCenter.default.postOnMainThread(name: Self.favoriteStickersDidChange, object: nil)

            // Use the stored contentType so we delete the file we actually wrote.
            guard
                let stickerDataUrl = self.stickerDataUrl(
                    stickerInfo: stickerInfo,
                    contentType: removedFavorite.contentType,
                    isFavorites: true,
                    verifyExists: true,
                )
            else {
                // The sticker file is already deleted, no need to delete.
                return
            }

            do {
                try OWSFileSystem.deleteFileIfExists(url: stickerDataUrl)
            } catch {
                owsFailDebug("Error: \(error)")
            }
        }
    }

    public func filePathsForAllFavoritedStickers(transaction: DBReadTransaction) -> [String] {
        var filePaths = [String]()
        let favoritedStickers = stickerFavoriteStore.downloadedFavoritedStickers(tx: transaction)
        for favorite in favoritedStickers {
            guard let packKey = favorite.packKey else {
                owsFailDebug("Favorited sticker missing packKey")
                continue
            }
            let stickerInfo = StickerInfo(packId: favorite.packId, packKey: packKey, stickerId: favorite.stickerId)
            if
                let stickerDataUrl = stickerDataUrl(
                    stickerInfo: stickerInfo,
                    contentType: favorite.contentType,
                    isFavorites: true,
                    verifyExists: false,
                )
            {
                filePaths.append(stickerDataUrl.path)
            }
        }
        return filePaths
    }

    public func isStickerFavorited(stickerInfo: StickerInfo, tx: DBReadTransaction) -> Bool {
        return stickerFavoriteStore.isFavoritedSticker(stickerInfo: stickerInfo, tx: tx)
    }

    public func stickerFavoriteCount(tx: DBReadTransaction) -> Int {
        return stickerFavoriteStore.stickerFavoriteCount(tx: tx)
    }

    public func fetchFavoriteStickerRecord(packId: Data, stickerId: UInt32, tx: DBReadTransaction) -> FavoriteStickerRecord? {
        stickerFavoriteStore.fetchRecord(packId: packId, stickerId: stickerId, tx: tx)
    }

    public func fetchAllFavoritedAndUnfavoritedStickers(tx: DBReadTransaction) -> [FavoriteStickerRecord] {
        stickerFavoriteStore.favoritedAndUnfavoritedStickers(tx: tx)
    }

    public func fetchAllFavoritedStickerInfos(tx: DBReadTransaction) -> [StickerInfo] {
        stickerFavoriteStore.downloadedFavoritedStickers(tx: tx).compactMap {
            guard let packKey = $0.packKey else {
                owsFailDebug("Favorited sticker should always have packKey")
                return nil
            }
            let stickerInfo = StickerInfo(packId: $0.packId, packKey: packKey, stickerId: $0.stickerId)
            return stickerInfo
        }
    }

    func enumerateAllStickerFavorites(
        tx: DBReadTransaction,
        block: (FavoriteStickerRecord) throws(CancellationError) -> Bool,
    ) throws(CancellationError) {
        try stickerFavoriteStore.enumerateAllStickerFavorites(tx: tx, block: block)
    }

    public func fetchAllInstalledAndUninstalledStickers(tx: DBReadTransaction) -> [StickerPackRecord] {
        stickerPackStore.installedAndUninstalledStickerPacks(tx: tx)
    }

    public func fetchAllHiddenAndUnhiddenStickerPacks(tx: DBReadTransaction) -> [StickerPackRecord] {
        stickerPackStore.hiddenAndUnhiddenStickerPacks(tx: tx)
    }

    // MARK: - StickerPack Download Task Queue

    private struct StickerPackDownloadTaskRecord: TaskRecord {
        struct ID: Hashable {
            let rowId: QueuedStickerPackDownload.RowId
            let packId: Data
            let packKey: Data
            let sortOrder: Int64?
            let wasLocallyInitiated: Bool
        }

        let id: ID
    }

    private class StickerPackDownloadTaskRecordStore: TaskRecordStore {
        typealias Record = StickerPackDownloadTaskRecord

        private let store: StickerPackDownloadStore
        init(store: StickerPackDownloadStore) {
            self.store = store
        }

        func peek(count: UInt, tx: DBReadTransaction) -> [StickerPackDownloadTaskRecord] {
            return store.peek(count: count, tx: tx).map {
                return StickerPackDownloadTaskRecord(id: StickerPackDownloadTaskRecord.ID(
                    rowId: $0.id!,
                    packId: $0.packId,
                    packKey: $0.packKey,
                    sortOrder: $0.sortOrder,
                    wasLocallyInitiated: $0.wasLocallyInitiated,
                ))
            }
        }

        func removeRecord(recordId: StickerPackDownloadTaskRecord.ID, tx: DBWriteTransaction) {
            store.removeRecordFromQueue(recordId: recordId.rowId, tx: tx)
        }
    }

    private final class StickerPackDownloadTaskRunner: TaskRecordRunner {
        typealias Record = StickerPackDownloadTaskRecord
        typealias Store = StickerPackDownloadTaskRecordStore

        weak var stickerManager: StickerManager?
        let stickerDownloader: StickerDownloader
        let store: StickerPackDownloadTaskRecordStore
        let db: DB
        init(store: StickerPackDownloadTaskRecordStore, db: DB, stickerDownloader: StickerDownloader) {
            self.store = store
            self.db = db
            self.stickerDownloader = stickerDownloader
        }

        func runTask(
            recordId: Record.ID,
            loader: TaskQueueLoader<StickerPackDownloadTaskRunner>,
        ) async -> TaskRecordResult {
            guard let stickerManager else {
                return .unretryableError(OWSGenericError("Missing sticker manager in StickerPackDownloadTaskRunner"))
            }
            let stickerPackInfo = StickerPackInfo(
                packId: recordId.packId,
                packKey: recordId.packKey,
            )
            do {
                let alreadyInstalled = db.read { tx in
                    stickerManager.isStickerPackInstalled(stickerPackInfo: stickerPackInfo, transaction: tx)
                }
                guard !alreadyInstalled else {
                    return .success
                }

                let stickerPack = try await stickerDownloader.downloadStickerPack(
                    stickerPackInfo: stickerPackInfo,
                )

                await db.awaitableWrite { tx in
                    stickerManager.upsertStickerPack(
                        stickerPack: stickerPack,
                        installMode: .install,
                        wasLocallyInitiated: recordId.wasLocallyInitiated,
                        sortOrder: recordId.sortOrder,
                        transaction: tx,
                    )
                }
                return .success
            } catch {
                Logger.error("Failed to download sticker: \(error)")
                return .unretryableError(error)
            }
        }

        func didSucceed(recordId: Record.ID, tx: DBWriteTransaction) { }

        func didFail(
            recordId: Record.ID,
            error: any Error,
            isRetryable: Bool,
            tx: DBWriteTransaction,
        ) { }

        func didObsolete(recordId: Record.ID, tx: DBWriteTransaction) { }
    }
}

// MARK: -

// These methods are used to maintain a "string set":
// A set (no duplicates) of strings stored as a list.
// As a bonus, the set is stored in order of descending recency.
private extension NewKeyValueStore {
    func prependToOrderedUniqueArray(
        key: String,
        value: String,
        maxCount: Int? = nil,
        tx: DBWriteTransaction,
    ) {
        // Prepend value to ensure descending order of recency.
        var orderedArray = [value]
        if let storedValue = try? fetchJSONAsValue([String].self, forKey: key, tx: tx) {
            orderedArray += storedValue.filter { $0 != value }
        }
        if let maxCount {
            orderedArray = Array(orderedArray.prefix(maxCount))
        }
        writeValueAsJSON(orderedArray, forKey: key, tx: tx)
    }

    func removeFromOrderedUniqueArray(key: String, value: String, tx: DBWriteTransaction) {
        var orderedArray = [String]()
        if let storedValue = try? fetchJSONAsValue([String].self, forKey: key, tx: tx) {
            guard storedValue.contains(value) else {
                // No work to do.
                return
            }
            orderedArray += storedValue.filter { $0 != value }
        }
        writeValueAsJSON(orderedArray, forKey: key, tx: tx)
    }

    func orderedUniqueArray(forKey key: String, tx: DBReadTransaction) -> [String] {
        return (try? fetchJSONAsValue([String].self, forKey: key, tx: tx)) ?? []
    }
}
