//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Testing
import UIKit

@testable import SignalServiceKit

@MainActor
final class HiddenStickerPackStorageServiceTest {
    private let db = InMemoryDB()
    private let clock = AtomicValue(Date(millisecondsSince1970: 1_700_000_000_000), lock: .init())
    private let stickerPackStore = StickerPackStore()

    private let stickerDownloader = MockStickerDownloader(stickerData: UIImage(systemName: "circle")!.pngData()!)
    private let storageServiceManager = HiddenStickerPackRecordingStorageServiceManager()
    private let stickerManager: StickerManager
    private let recordUpdater: StorageServiceHiddenStickerPackRecordUpdater
    private let installedRecordUpdater: StorageServiceInstalledStickerPackRecordUpdater
    private let tempDirPath: String

    init() {
        let clock = self.clock
        let dateProvider = { clock.get() }
        let appReadiness = AppReadinessMock()
        let tsAccountManager = MockTSAccountManager()
        tsAccountManager.registrationStateMock = { .unregistered }

        self.tempDirPath = OWSFileSystem.temporaryFilePath(isAvailableWhileDeviceLocked: false).appendingPathComponent("HiddenStickerPackStorageServiceTest-\(UUID().uuidString)")
        OWSFileSystem.ensureDirectoryExists(tempDirPath)

        self.stickerManager = StickerManager(
            appReadiness: appReadiness,
            dateProvider: dateProvider,
            attachmentStore: AttachmentStore(),
            attachmentDownloadStore: AttachmentDownloadStore(dateProvider: dateProvider),
            tsAccountManager: tsAccountManager,
            messageSenderJobQueue: MessageSenderJobQueue(appReadiness: appReadiness),
            interactionStore: InteractionStoreImpl(),
            cacheDirUrl: URL(fileURLWithPath: self.tempDirPath),
            stickerFavoriteStore: StickerFavoriteStore(),
            stickerPackStore: stickerPackStore,
            storageServiceManager: storageServiceManager,
            stickerDownloader: stickerDownloader,
            db: db,
        )
        self.recordUpdater = StorageServiceHiddenStickerPackRecordUpdater(stickerManager: stickerManager)
        self.installedRecordUpdater = StorageServiceInstalledStickerPackRecordUpdater(stickerManager: stickerManager)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: tempDirPath)
    }

    // MARK: - Merge: remote hidden

    @Test
    func mergeHiddenWithNoLocalRecordInsertsHiddenStub() async throws {
        let info = randomPackInfo()

        let needsUpdate = await merge(remoteHidden(info))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(!pack.isInstalled)
        #expect(pack.packKey == info.packKey)
        #expect(pack.uninstalledAt == 0)
        #expect(pack.unhiddenAt == 0)
        #expect(stickerDownloader.packFetchCount.get() == 0)
        // Remote-initiated hides shouldn't echo back to Storage Service.
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
        db.read { tx in
            #expect(!stickerManager.isStickerPackSaved(stickerPackInfo: info, transaction: tx))
        }
    }

    @Test
    func mergeHiddenUninstallsAndHidesInstalledPack() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        try await waitUntil { self.installedStickerCount(info) > 0 }
        storageServiceManager.reset()

        let needsUpdate = await merge(remoteHidden(info))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(!pack.isInstalled)
        #expect(pack.packKey == info.packKey)
        // Hiding an installed pack uninstalls it at the current time.
        #expect(pack.uninstalledAt == Int64(nowMs))
        #expect(pack.unhiddenAt == 0)
        #expect(installedStickerCount(info) == 0)
        #expect(try packRowCount() == 1)
        // Remote-initiated hides (and their implicit uninstalls) shouldn't echo back to Storage Service.
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
        db.read { tx in
            #expect(!stickerManager.isStickerPackInstalled(stickerPackInfo: info, transaction: tx))
            #expect(!stickerManager.installedStickerPacks(transaction: tx).contains { $0.packId == info.packId })
        }
    }

    @Test
    func mergeHiddenOverUninstalledPackPreservesUninstalledAt() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        let uninstalledAt = nowMs - 1_000
        await uninstallLocally(info, uninstalledAt: uninstalledAt)
        storageServiceManager.reset()

        let needsUpdate = await merge(remoteHidden(info))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(!pack.isInstalled)
        #expect(pack.uninstalledAt == Int64(uninstalledAt))
        #expect(try packRowCount() == 1)
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func mergeHiddenOverUninstalledTombstonePreservesUninstalledAt() async throws {
        let info = randomPackInfo()
        let deletedAt = nowMs - 1_000
        _ = await mergeInstalled(remoteUninstalled(info.packId, deletedAt: deletedAt))
        #expect(try #require(fetchPack(info)).isTombstone)

        let needsUpdate = await merge(remoteHidden(info))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        // The hidden stub carries the pack key from the hidden record.
        #expect(!pack.isTombstone)
        #expect(pack.packKey == info.packKey)
        #expect(pack.uninstalledAt == Int64(deletedAt))
        #expect(try packRowCount() == 1)
    }

    @Test
    func mergeHiddenOverAlreadyHiddenPackIsNoOp() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        let uninstalledAt = nowMs - 1_000
        await uninstallLocally(info, uninstalledAt: uninstalledAt)
        await hideLocally(info)
        storageServiceManager.reset()

        #expect(!(await merge(remoteHidden(info))))

        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(pack.uninstalledAt == Int64(uninstalledAt))
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
    }

    @Test
    func mergeHiddenOverUnhiddenTombstoneHidesPack() async throws {
        let info = randomPackInfo()
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs - 1_000))
        #expect(try #require(fetchPack(info)).isTombstone)

        let needsUpdate = await merge(remoteHidden(info))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(pack.packKey == info.packKey)
        #expect(pack.unhiddenAt == 0)
        #expect(pack.uninstalledAt == 0)
        #expect(try packRowCount() == 1)
    }

    @Test
    func mergeHiddenOverUnhiddenAndUninstalledTombstonePreservesUninstalledAt() async throws {
        let info = randomPackInfo()
        let deletedAt = nowMs - 2_000
        _ = await mergeInstalled(remoteUninstalled(info.packId, deletedAt: deletedAt))
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs - 1_000))

        let needsUpdate = await merge(remoteHidden(info))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(pack.unhiddenAt == 0)
        #expect(pack.uninstalledAt == Int64(deletedAt))
        #expect(try packRowCount() == 1)
    }

    @Test
    func mergeHiddenWithInvalidPackKeyNeedsUpdate() async throws {
        let packId = Randomness.generateRandomBytes(16)
        var builder = StorageServiceProtoHiddenStickerPackRecord.builder()
        builder.setPackID(packId)

        let needsUpdate = await merge(builder.buildInfallibly())

        #expect(needsUpdate)
        #expect(db.read { tx in stickerManager.fetchStickerPack(stickerPackId: packId, transaction: tx) } == nil)
        #expect(stickerDownloader.packFetchCount.get() == 0)
    }

    // MARK: - Merge: remote unhidden

    @Test
    func mergeUnhiddenWithNoLocalRecordInsertsTombstone() async throws {
        let info = randomPackInfo()
        let unhiddenAt = nowMs

        let needsUpdate = await merge(remoteUnhidden(info.packId, unhiddenAt: unhiddenAt))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isTombstone)
        #expect(!pack.isHidden)
        #expect(!pack.isInstalled)
        #expect(pack.unhiddenAt == Int64(unhiddenAt))
        #expect(pack.uninstalledAt == 0)
        #expect(stickerDownloader.packFetchCount.get() == 0)
        db.read { tx in
            #expect(!stickerManager.isStickerPackSaved(stickerPackInfo: info, transaction: tx))
        }
    }

    @Test
    func mergeUnhiddenReplacesHiddenStubWithTombstone() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        storageServiceManager.reset()

        let unhiddenAt = nowMs + 1_000
        let needsUpdate = await merge(remoteUnhidden(info.packId, unhiddenAt: unhiddenAt))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(!pack.isHidden)
        #expect(pack.isTombstone)
        #expect(pack.unhiddenAt == Int64(unhiddenAt))
        #expect(pack.uninstalledAt == 0)
        #expect(try packRowCount() == 1)
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
    }

    @Test
    func mergeUnhiddenOverHiddenUninstalledPackPreservesUninstalledAt() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        let uninstalledAt = nowMs - 2_000
        await uninstallLocally(info, uninstalledAt: uninstalledAt)
        await hideLocally(info)

        let unhiddenAt = nowMs + 1_000
        let needsUpdate = await merge(remoteUnhidden(info.packId, unhiddenAt: unhiddenAt))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(!pack.isHidden)
        #expect(pack.isTombstone)
        #expect(!pack.isInstalled)
        #expect(pack.unhiddenAt == Int64(unhiddenAt))
        #expect(pack.uninstalledAt == Int64(uninstalledAt))
        #expect(try packRowCount() == 1)
    }

    @Test
    func mergeUnhiddenOverPackHiddenWhileInstalledPreservesUninstalledAt() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        // Hiding an installed pack uninstalls it at `now`.
        await hideLocally(info)
        let hiddenPack = try #require(fetchPack(info))
        #expect(hiddenPack.uninstalledAt == Int64(nowMs))

        let unhiddenAt = nowMs + 1_000
        #expect(!(await merge(remoteUnhidden(info.packId, unhiddenAt: unhiddenAt))))

        let pack = try #require(fetchPack(info))
        #expect(!pack.isHidden)
        #expect(pack.unhiddenAt == Int64(unhiddenAt))
        #expect(pack.uninstalledAt == Int64(nowMs))
    }

    @Test
    func mergeUnhiddenOverInstalledPackSetsUnhiddenAt() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 3)

        let unhiddenAt = nowMs
        let needsUpdate = await merge(remoteUnhidden(info.packId, unhiddenAt: unhiddenAt))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isInstalled)
        #expect(!pack.isHidden)
        #expect(!pack.isTombstone)
        #expect(pack.sortOrder == 3)
        #expect(pack.unhiddenAt == Int64(unhiddenAt))
    }

    @Test
    func mergeUnhiddenOverUninstalledTombstoneSetsUnhiddenAt() async throws {
        let info = randomPackInfo()
        let deletedAt = nowMs - 1_000
        _ = await mergeInstalled(remoteUninstalled(info.packId, deletedAt: deletedAt))

        let unhiddenAt = nowMs
        #expect(!(await merge(remoteUnhidden(info.packId, unhiddenAt: unhiddenAt))))

        let pack = try #require(fetchPack(info))
        #expect(pack.isTombstone)
        #expect(pack.unhiddenAt == Int64(unhiddenAt))
        #expect(pack.uninstalledAt == Int64(deletedAt))
        #expect(try packRowCount() == 1)
    }

    @Test
    func mergeNewerUnhideUpdatesTimestamp() async throws {
        let info = randomPackInfo()
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs))

        let newUnhiddenAt = nowMs + 5_000
        #expect(!(await merge(remoteUnhidden(info.packId, unhiddenAt: newUnhiddenAt))))

        let pack = try #require(fetchPack(info))
        #expect(pack.unhiddenAt == Int64(newUnhiddenAt))
        #expect(try packRowCount() == 1)
    }

    @Test
    func mergeOlderUnhideKeepsLocalTimestampAndNeedsUpdate() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        await installLocally(info, sortOrder: 0, wasLocallyInitiated: true)
        #expect(try #require(fetchPack(info)).unhiddenAt == Int64(nowMs))

        let needsUpdate = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs - 1_000))

        // Local is newer, so Storage Service needs our version.
        #expect(needsUpdate)
        #expect(try #require(fetchPack(info)).unhiddenAt == Int64(nowMs))
    }

    @Test
    func mergeSameUnhideIsNoOp() async throws {
        let info = randomPackInfo()
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs))

        #expect(!(await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs))))
        #expect(try #require(fetchPack(info)).unhiddenAt == Int64(nowMs))
    }

    // MARK: - Local changes record pending updates

    @Test
    func localHideWithNoRecordInsertsStubAndRecordsPendingUpdate() async throws {
        let info = randomPackInfo()

        await hideLocally(info)

        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(pack.packKey == info.packKey)
        #expect(pack.uninstalledAt == 0)
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: info.packId)])
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func localHideOfInstalledPackUninstallsAndRecordsBothPendingUpdates() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        try await waitUntil { self.installedStickerCount(info) > 0 }
        storageServiceManager.reset()

        await hideLocally(info)

        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(!pack.isInstalled)
        #expect(pack.uninstalledAt == Int64(nowMs))
        #expect(installedStickerCount(info) == 0)
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: info.packId)])
        // The implicit uninstall must also be synced.
        #expect(storageServiceManager.installedStickerPackIds == [StickerPackId(packId: info.packId)])
    }

    @Test
    func localHideOfUninstalledPackPreservesUninstalledAt() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        let uninstalledAt = nowMs - 1_000
        await uninstallLocally(info, uninstalledAt: uninstalledAt)
        storageServiceManager.reset()

        await hideLocally(info)

        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(pack.uninstalledAt == Int64(uninstalledAt))
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: info.packId)])
        // Already uninstalled; nothing changed for the installed record.
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func repeatedLocalHideIsNoOp() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        storageServiceManager.reset()

        await hideLocally(info)

        #expect(try #require(fetchPack(info)).isHidden)
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
    }

    @Test
    func localInstallOfHiddenPackUnhidesAndRecordsPendingUpdates() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        storageServiceManager.reset()

        await installLocally(info, sortOrder: 0, wasLocallyInitiated: true)

        let pack = try #require(fetchPack(info))
        #expect(pack.isInstalled)
        #expect(!pack.isHidden)
        #expect(!pack.isStub)
        #expect(pack.unhiddenAt == Int64(nowMs))
        #expect(pack.uninstalledAt == 0)
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: info.packId)])
        #expect(storageServiceManager.installedStickerPackIds == [StickerPackId(packId: info.packId)])
    }

    @Test
    func localInstallOfHiddenUninstalledPackClearsUninstalledAt() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs - 2_000)
        await hideLocally(info)
        #expect(try #require(fetchPack(info)).uninstalledAt == Int64(nowMs - 2_000))
        storageServiceManager.reset()

        await installLocally(info, sortOrder: 0, wasLocallyInitiated: true)

        let pack = try #require(fetchPack(info))
        #expect(pack.isInstalled)
        #expect(!pack.isHidden)
        #expect(pack.uninstalledAt == 0)
        #expect(pack.unhiddenAt == Int64(nowMs))
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: info.packId)])
    }

    @Test
    func remoteInstallOfHiddenPackUnhidesWithoutRecordingPendingUpdate() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        storageServiceManager.reset()

        _ = await mergeInstalled(remoteInstalled(info, position: 2))

        let pack = try await waitForPack(info) { $0.isInstalled }
        #expect(!pack.isHidden)
        #expect(pack.sortOrder == 2)
        #expect(pack.unhiddenAt == Int64(nowMs))
        #expect(pack.packKey == info.packKey)
        #expect(stickerDownloader.packFetchCount.get() == 1)
        // Remote-initiated unhides shouldn't echo back to Storage Service.
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func remoteInstallOfHiddenUninstalledPackClearsUninstalledAt() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs - 2_000)
        await hideLocally(info)

        _ = await mergeInstalled(remoteInstalled(info, position: 1))

        let pack = try await waitForPack(info) { $0.isInstalled }
        #expect(!pack.isHidden)
        #expect(pack.uninstalledAt == 0)
        #expect(pack.unhiddenAt == Int64(nowMs))
        #expect(try packRowCount() == 1)
    }

    @Test
    func installOverUnhiddenTombstoneKeepsOriginalUnhiddenAt() async throws {
        let info = randomPackInfo()
        let unhiddenAt = nowMs - 1_000
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: unhiddenAt))
        storageServiceManager.reset()

        await installLocally(info, sortOrder: 0, wasLocallyInitiated: true)

        let pack = try #require(fetchPack(info))
        #expect(pack.isInstalled)
        #expect(!pack.isTombstone)
        // Unhidden status is left for HiddenStickerPackExpirationJob, not bumped or cleared.
        #expect(pack.unhiddenAt == Int64(unhiddenAt))
        #expect(storageServiceManager.hiddenStickerPackIds.isEmpty)
    }

    // MARK: - Build record

    @Test
    func buildRecordForHiddenPack() async throws {
        let info = randomPackInfo()
        await hideLocally(info)

        let record = try #require(buildRecord(info.packId))
        #expect(record.packID == info.packId)
        #expect(record.packKey == info.packKey)
        #expect(record.unhiddenAtTimestamp == 0)
    }

    @Test
    func buildRecordForHiddenUninstalledPack() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs - 1_000)
        await hideLocally(info)

        let record = try #require(buildRecord(info.packId))
        #expect(record.packID == info.packId)
        #expect(record.packKey == info.packKey)
        #expect(record.unhiddenAtTimestamp == 0)

        // The installed record is still built independently, as uninstalled.
        let installedRecord = try #require(buildInstalledRecord(info.packId))
        #expect(installedRecord.packKey == nil)
        #expect(installedRecord.deletedAtTimestamp == nowMs - 1_000)
    }

    @Test
    func buildRecordForUnhiddenPackOmitsKey() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        await installLocally(info, sortOrder: 0, wasLocallyInitiated: true)

        let record = try #require(buildRecord(info.packId))
        #expect(record.packID == info.packId)
        #expect(record.packKey == nil)
        #expect(record.unhiddenAtTimestamp == nowMs)
    }

    @Test
    func buildRecordForUnhiddenUninstalledTombstone() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs - 2_000)
        await hideLocally(info)
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs))

        let record = try #require(buildRecord(info.packId))
        #expect(record.packID == info.packId)
        #expect(record.packKey == nil)
        #expect(record.unhiddenAtTimestamp == nowMs)

        let installedRecord = try #require(buildInstalledRecord(info.packId))
        #expect(installedRecord.packKey == nil)
        #expect(installedRecord.deletedAtTimestamp == nowMs - 2_000)
    }

    @Test
    func buildRecordForMissingPackIsNil() async throws {
        #expect(buildRecord(Randomness.generateRandomBytes(16)) == nil)
    }

    @Test
    func hiddenStubHasNoInstalledRecord() async throws {
        // A hidden stub isn't installed or uninstalled, so it has no installed record.
        let info = randomPackInfo()
        await hideLocally(info)
        #expect(buildInstalledRecord(info.packId) == nil)
    }

    @Test
    func buildThenMergeHiddenRoundTripsOnAnotherDevice() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        let record = try #require(buildRecord(info.packId))

        let other = HiddenStickerPackStorageServiceTest()
        await other.installLocally(info, sortOrder: 0)
        _ = await other.merge(record)

        let pack = try #require(other.fetchPack(info))
        #expect(pack.isHidden)
        #expect(!pack.isInstalled)
        #expect(pack.packKey == info.packKey)
    }

    @Test
    func buildThenMergeUnhiddenRoundTripsOnAnotherDevice() async throws {
        let info = randomPackInfo()
        await hideLocally(info)
        await installLocally(info, sortOrder: 0, wasLocallyInitiated: true)
        let record = try #require(buildRecord(info.packId))

        let other = HiddenStickerPackStorageServiceTest()
        await other.hideLocally(info)
        _ = await other.merge(record)

        let pack = try #require(other.fetchPack(info))
        #expect(!pack.isHidden)
        #expect(pack.unhiddenAt == Int64(nowMs))
    }

    // MARK: - Expiration

    @Test
    func expirationJobDeletesExpiredUnhiddenTombstone() async throws {
        let job = expirationJob()
        let unhidden = randomPackInfo()
        let hidden = randomPackInfo()
        _ = await merge(remoteUnhidden(unhidden.packId, unhiddenAt: nowMs))
        await hideLocally(hidden)
        storageServiceManager.reset()

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        #expect(next.packId == unhidden.packId)
        #expect(job.expirationDate(ofElement: next) == now.addingTimeInterval(HiddenStickerPackExpirationJob.unhiddenAtExpiresAt))

        await db.awaitableWrite { tx in job.deleteExpiredElement(next, tx: tx) }

        #expect(fetchPack(unhidden) == nil)
        #expect(try #require(fetchPack(hidden)).isHidden)
        db.read { tx in #expect(job.nextExpiringElement(tx: tx) == nil) }
        // Deleting the row should also delete the remote record.
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: unhidden.packId)])
        #expect(buildRecord(unhidden.packId) == nil)
    }

    @Test
    func expirationJobKeepsUnhiddenUninstalledRowAndClearsUnhiddenAt() async throws {
        let job = expirationJob()
        let info = randomPackInfo()
        let deletedAt = nowMs - 1_000
        _ = await mergeInstalled(remoteUninstalled(info.packId, deletedAt: deletedAt))
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs))
        storageServiceManager.reset()

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        await db.awaitableWrite { tx in job.deleteExpiredElement(next, tx: tx) }

        // The row is still needed for the installed record.
        let pack = try #require(fetchPack(info))
        #expect(pack.unhiddenAt == 0)
        #expect(pack.uninstalledAt == Int64(deletedAt))
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: info.packId)])
        #expect(buildRecord(info.packId) == nil)
        #expect(try #require(buildInstalledRecord(info.packId)).deletedAtTimestamp == deletedAt)
        db.read { tx in #expect(job.nextExpiringElement(tx: tx) == nil) }
    }

    @Test
    func expirationJobKeepsUnhiddenInstalledPackAndClearsUnhiddenAt() async throws {
        let job = expirationJob()
        let info = randomPackInfo()
        await hideLocally(info)
        await installLocally(info, sortOrder: 0, wasLocallyInitiated: true)
        storageServiceManager.reset()

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        await db.awaitableWrite { tx in job.deleteExpiredElement(next, tx: tx) }

        let pack = try #require(fetchPack(info))
        #expect(pack.isInstalled)
        #expect(pack.unhiddenAt == 0)
        #expect(buildRecord(info.packId) == nil)
        #expect(storageServiceManager.hiddenStickerPackIds == [StickerPackId(packId: info.packId)])
    }

    @Test
    func expirationJobReturnsOldestFirst() async throws {
        let job = expirationJob()
        let older = randomPackInfo()
        let newer = randomPackInfo()
        _ = await merge(remoteUnhidden(newer.packId, unhiddenAt: nowMs))
        _ = await merge(remoteUnhidden(older.packId, unhiddenAt: nowMs - 1_000))

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        #expect(next.packId == older.packId)
    }

    @Test
    func installedExpirationJobKeepsHiddenUninstalledPack() async throws {
        let job = installedExpirationJob()
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs - 1_000)
        await hideLocally(info)
        storageServiceManager.reset()

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        #expect(next.packId == info.packId)
        await db.awaitableWrite { tx in job.deleteExpiredElement(next, tx: tx) }

        // The hidden status must survive the uninstall expiring.
        let pack = try #require(fetchPack(info))
        #expect(pack.isHidden)
        #expect(pack.uninstalledAt == 0)
        #expect(buildInstalledRecord(info.packId) == nil)
        #expect(try #require(buildRecord(info.packId)).packKey == info.packKey)
    }

    @Test
    func installedExpirationJobKeepsUnhiddenUninstalledTombstone() async throws {
        let job = installedExpirationJob()
        let info = randomPackInfo()
        _ = await mergeInstalled(remoteUninstalled(info.packId, deletedAt: nowMs - 1_000))
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs))

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        await db.awaitableWrite { tx in job.deleteExpiredElement(next, tx: tx) }

        // The unhidden status must survive the uninstall expiring.
        let pack = try #require(fetchPack(info))
        #expect(pack.uninstalledAt == 0)
        #expect(pack.unhiddenAt == Int64(nowMs))
        #expect(buildInstalledRecord(info.packId) == nil)
        #expect(try #require(buildRecord(info.packId)).unhiddenAtTimestamp == nowMs)
    }

    @Test
    func bothExpirationJobsEventuallyDeleteUnhiddenUninstalledTombstone() async throws {
        let hiddenJob = expirationJob()
        let installedJob = installedExpirationJob()
        let info = randomPackInfo()
        _ = await mergeInstalled(remoteUninstalled(info.packId, deletedAt: nowMs - 1_000))
        _ = await merge(remoteUnhidden(info.packId, unhiddenAt: nowMs))

        let installedNext = try #require(db.read { tx in installedJob.nextExpiringElement(tx: tx) })
        await db.awaitableWrite { tx in installedJob.deleteExpiredElement(installedNext, tx: tx) }
        #expect(fetchPack(info) != nil)

        let hiddenNext = try #require(db.read { tx in hiddenJob.nextExpiringElement(tx: tx) })
        await db.awaitableWrite { tx in hiddenJob.deleteExpiredElement(hiddenNext, tx: tx) }
        #expect(fetchPack(info) == nil)
    }

    // MARK: - Fetching

    @Test
    func hiddenAndUnhiddenExcludesOtherPacks() async throws {
        let hidden = randomPackInfo()
        let hiddenUninstalled = randomPackInfo()
        let unhiddenTombstone = randomPackInfo()
        let unhiddenInstalled = randomPackInfo()
        let installed = randomPackInfo()
        let uninstalled = randomPackInfo()
        let savedOnly = randomPackInfo()

        await hideLocally(hidden)
        await installLocally(hiddenUninstalled, sortOrder: 0)
        await uninstallLocally(hiddenUninstalled, uninstalledAt: nowMs)
        await hideLocally(hiddenUninstalled)
        _ = await merge(remoteUnhidden(unhiddenTombstone.packId, unhiddenAt: nowMs))
        await hideLocally(unhiddenInstalled)
        await installLocally(unhiddenInstalled, sortOrder: 1, wasLocallyInitiated: true)
        await installLocally(installed, sortOrder: 2)
        await installLocally(uninstalled, sortOrder: 3)
        await uninstallLocally(uninstalled, uninstalledAt: nowMs)
        await db.awaitableWrite { tx in
            var pack = packRecord(savedOnly)
            pack.insert(tx: tx)
        }

        let packIds = Set(db.read { tx in
            stickerManager.fetchAllHiddenAndUnhiddenStickerPacks(tx: tx).map(\.packId)
        })
        #expect(packIds == Set([
            hidden.packId,
            hiddenUninstalled.packId,
            unhiddenTombstone.packId,
            unhiddenInstalled.packId,
        ]))
    }

    // MARK: - Helpers

    private var now: Date {
        clock.get()
    }

    private var nowMs: UInt64 {
        now.ows_millisecondsSince1970
    }

    private func expirationJob() -> HiddenStickerPackExpirationJob {
        HiddenStickerPackExpirationJob(
            dateProvider: { [clock] in clock.get() },
            db: db,
            stickerPackStore: stickerPackStore,
            storageServiceManager: storageServiceManager,
        )
    }

    private func installedExpirationJob() -> InstalledStickerPackExpirationJob {
        InstalledStickerPackExpirationJob(
            dateProvider: { [clock] in clock.get() },
            db: db,
            stickerPackStore: stickerPackStore,
            storageServiceManager: storageServiceManager,
        )
    }

    private func merge(_ record: StorageServiceProtoHiddenStickerPackRecord) async -> Bool {
        let needsUpdate = await db.awaitableWrite { tx in
            switch recordUpdater.mergeRecord(record, transaction: tx) {
            case .merged(let needsUpdate, _, _):
                return needsUpdate
            case .invalid:
                Issue.record("Unexpected invalid merge")
                return false
            }
        }
        await runQueuedDownloads()
        return needsUpdate
    }

    /// Merges an installed sticker pack record, then runs any downloads it
    /// queued. The account is unregistered, so the `downloadPendingStickerPacks`
    /// call that the merge schedules returns early and doesn't fetch the
    /// default packs.
    private func mergeInstalled(_ record: StorageServiceProtoInstalledStickerPackRecord) async -> Bool {
        let needsUpdate = await db.awaitableWrite { tx in
            switch installedRecordUpdater.mergeRecord(record, transaction: tx) {
            case .merged(let needsUpdate, _, _):
                return needsUpdate
            case .invalid:
                Issue.record("Unexpected invalid merge")
                return false
            }
        }
        await runQueuedDownloads()
        return needsUpdate
    }

    private func runQueuedDownloads() async {
        do {
            try await stickerManager.runQueuedStickerPackDownloads()
        } catch {
            Issue.record("Queued sticker pack downloads failed: \(error)")
        }
    }

    private func buildRecord(_ packId: Data) -> StorageServiceProtoHiddenStickerPackRecord? {
        db.read { tx in
            recordUpdater.buildRecord(for: StickerPackId(packId: packId), unknownFields: nil, transaction: tx)
        }
    }

    private func buildInstalledRecord(_ packId: Data) -> StorageServiceProtoInstalledStickerPackRecord? {
        db.read { tx in
            installedRecordUpdater.buildRecord(for: StickerPackId(packId: packId), unknownFields: nil, transaction: tx)
        }
    }

    private func remoteHidden(_ info: StickerPackInfo) -> StorageServiceProtoHiddenStickerPackRecord {
        var builder = StorageServiceProtoHiddenStickerPackRecord.builder()
        builder.setPackID(info.packId)
        builder.setPackKey(info.packKey)
        return builder.buildInfallibly()
    }

    /// Unhidden packs don't carry a pack key.
    private func remoteUnhidden(_ packId: Data, unhiddenAt: UInt64) -> StorageServiceProtoHiddenStickerPackRecord {
        var builder = StorageServiceProtoHiddenStickerPackRecord.builder()
        builder.setPackID(packId)
        builder.setUnhiddenAtTimestamp(unhiddenAt)
        return builder.buildInfallibly()
    }

    private func remoteInstalled(_ info: StickerPackInfo, position: UInt32) -> StorageServiceProtoInstalledStickerPackRecord {
        var builder = StorageServiceProtoInstalledStickerPackRecord.builder()
        builder.setPackID(info.packId)
        builder.setPackKey(info.packKey)
        builder.setPosition(position)
        return builder.buildInfallibly()
    }

    private func remoteUninstalled(_ packId: Data, deletedAt: UInt64) -> StorageServiceProtoInstalledStickerPackRecord {
        var builder = StorageServiceProtoInstalledStickerPackRecord.builder()
        builder.setPackID(packId)
        builder.setDeletedAtTimestamp(deletedAt)
        return builder.buildInfallibly()
    }

    private func installLocally(_ info: StickerPackInfo, sortOrder: Int64, wasLocallyInitiated: Bool = false) async {
        await db.awaitableWrite { tx in
            stickerManager.installStickerPack(stickerPack: packRecord(info), wasLocallyInitiated: wasLocallyInitiated, transaction: tx)
            var pack = stickerManager.fetchStickerPack(stickerPackInfo: info, transaction: tx)!
            pack.updateWith(sortOrder: sortOrder, tx: tx)
        }
    }

    private func uninstallLocally(_ info: StickerPackInfo, uninstalledAt: UInt64) async {
        await db.awaitableWrite { tx in
            stickerManager.uninstallStickerPack(
                stickerPackInfo: info,
                wasLocallyInitiated: true,
                uninstalledAt: uninstalledAt,
                transaction: tx,
            )
        }
    }

    private func hideLocally(_ info: StickerPackInfo) async {
        await db.awaitableWrite { tx in
            stickerManager.hideStickerPack(packInfo: info, wasLocallyInitiated: true, transaction: tx)
        }
    }

    private func fetchPack(_ info: StickerPackInfo) -> StickerPackRecord? {
        db.read { tx in stickerManager.fetchStickerPack(stickerPackInfo: info, transaction: tx) }
    }

    private func waitForPack(
        _ info: StickerPackInfo,
        _ condition: @escaping (StickerPackRecord) -> Bool,
    ) async throws -> StickerPackRecord {
        try await waitUntil { self.fetchPack(info).map(condition) ?? false }
        return try #require(fetchPack(info))
    }

    private func packRowCount() throws -> Int {
        try db.read { tx in try StickerPackRecord.fetchCount(tx.database) }
    }

    /// Counts installed stickers using the full pack manifest, since hidden
    /// packs are replaced by stubs that have no items.
    private func installedStickerCount(_ info: StickerPackInfo) -> Int {
        db.read { tx in
            stickerManager.installedStickers(forStickerPack: packRecord(info), verifyExists: false, transaction: tx).count
        }
    }

    private func packRecord(_ info: StickerPackInfo) -> StickerPackRecord {
        let items = (0..<UInt32(4)).map {
            StickerPackItem(stickerId: $0, emojiString: "⭐️", contentType: MimeType.imagePng.rawValue)
        }
        return StickerPackRecord(info: info, title: nil, author: nil, cover: items[0], items: items)
    }

    private func randomPackInfo() -> StickerPackInfo {
        StickerPackInfo.parse(
            packId: Randomness.generateRandomBytes(16),
            packKey: Randomness.generateRandomBytes(StickerManager.packKeyLength),
        )!
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 10 * NSEC_PER_MSEC)
        }
    }
}

private class HiddenStickerPackRecordingStorageServiceManager: FakeStorageServiceManager {
    var hiddenStickerPackIds = Set<StickerPackId>()
    var installedStickerPackIds = Set<StickerPackId>()

    func reset() {
        hiddenStickerPackIds = []
        installedStickerPackIds = []
    }

    override func recordPendingUpdates(hiddenStickerPackIds: [StickerPackId]) {
        self.hiddenStickerPackIds.formUnion(hiddenStickerPackIds)
    }

    override func recordPendingUpdates(installedStickerPackIds: [StickerPackId]) {
        self.installedStickerPackIds.formUnion(installedStickerPackIds)
    }
}
