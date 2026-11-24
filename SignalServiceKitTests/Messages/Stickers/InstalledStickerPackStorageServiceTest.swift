//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Testing
import UIKit

@testable import SignalServiceKit

@MainActor
final class InstalledStickerPackStorageServiceTest {
    private let db = InMemoryDB()
    private let clock = AtomicValue(Date(millisecondsSince1970: 1_700_000_000_000), lock: .init())
    private let stickerPackStore = StickerPackStore()

    private let stickerDownloader = MockStickerDownloader(stickerData: UIImage(systemName: "circle")!.pngData()!)
    private let storageServiceManager = StickerPackRecordingStorageServiceManager()
    private let stickerManager: StickerManager
    private let recordUpdater: StorageServiceInstalledStickerPackRecordUpdater
    private let tempDirPath: String

    init() {
        let clock = self.clock
        let dateProvider = { clock.get() }
        let appReadiness = AppReadinessMock()
        let tsAccountManager = MockTSAccountManager()
        tsAccountManager.registrationStateMock = { .unregistered }

        self.tempDirPath = OWSFileSystem.temporaryFilePath(isAvailableWhileDeviceLocked: false).appendingPathComponent("StickerPackStorageServiceTest-\(UUID().uuidString)")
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
        self.recordUpdater = StorageServiceInstalledStickerPackRecordUpdater(stickerManager: stickerManager)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: tempDirPath)
    }

    // MARK: - Merge: remote installed

    @Test
    func mergeInstalledWithNoLocalRecordDownloadsAndInstalls() async throws {
        let info = randomPackInfo()

        let needsUpdate = await merge(remoteInstalled(info, position: 3))
        #expect(!needsUpdate)

        let pack = try await waitForPack(info) { $0.isInstalled }
        #expect(pack.sortOrder == 3)
        #expect(pack.uninstalledAt == 0)
        #expect(pack.packKey == info.packKey)
        #expect(stickerDownloader.packFetchCount.get() == 1)
        // Remote-initiated installs shouldn't echo back to Storage Service.
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func mergeInstalledUpdatesPositionOfInstalledPack() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 1)

        let needsUpdate = await merge(remoteInstalled(info, position: 7))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isInstalled)
        #expect(pack.sortOrder == 7)
        // Already installed; nothing to download.
        #expect(stickerDownloader.packFetchCount.get() == 0)
    }

    @Test
    func mergeInstalledWithSamePositionIsNoOp() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 2)

        #expect(!(await merge(remoteInstalled(info, position: 2))))
        #expect(try #require(fetchPack(info)).sortOrder == 2)
        #expect(stickerDownloader.packFetchCount.get() == 0)
    }

    @Test
    func mergeInstalledReinstallsLocallyUninstalledPack() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs - 1_000)

        let packFetchCountBefore = stickerDownloader.packFetchCount.get()
        let needsUpdate = await merge(remoteInstalled(info, position: 4))
        #expect(!needsUpdate)

        // Installed synchronously within the merge, without re-downloading the pack manifest.
        let pack = try #require(fetchPack(info))
        #expect(pack.isInstalled)
        #expect(pack.sortOrder == 4)
        #expect(pack.uninstalledAt == 0)
        #expect(stickerDownloader.packFetchCount.get() == packFetchCountBefore)
    }

    @Test
    func mergeInstalledReplacesTombstoneWithFullPack() async throws {
        let info = randomPackInfo()
        _ = await merge(remoteUninstalled(info.packId, deletedAt: nowMs - 1_000))
        #expect(try #require(fetchPack(info)).isTombstone)

        _ = await merge(remoteInstalled(info, position: 5))

        let pack = try await waitForPack(info) { $0.isInstalled }
        #expect(!pack.isTombstone)
        #expect(pack.packKey == info.packKey)
        #expect(pack.sortOrder == 5)
        #expect(pack.uninstalledAt == 0)
        #expect(try packRowCount() == 1)
    }

    @Test
    func mergeInstalledWithInvalidPackKeyNeedsUpdate() async throws {
        let packId = Randomness.generateRandomBytes(16)
        var builder = StorageServiceProtoInstalledStickerPackRecord.builder()
        builder.setPackID(packId)
        builder.setPosition(1)

        let needsUpdate = await merge(builder.buildInfallibly())

        #expect(needsUpdate)
        #expect(db.read { tx in stickerManager.fetchStickerPack(stickerPackId: packId, transaction: tx) } == nil)
        #expect(stickerDownloader.packFetchCount.get() == 0)
    }

    // MARK: - Merge: remote uninstalled

    @Test
    func mergeUninstalledUninstallsInstalledPack() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        try await waitUntil { self.installedStickerCount(info) > 0 }

        let deletedAt = nowMs + 1_000
        let needsUpdate = await merge(remoteUninstalled(info.packId, deletedAt: deletedAt))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(!pack.isInstalled)
        #expect(pack.uninstalledAt == Int64(deletedAt))
        // Non-default pack stickers are removed.
        #expect(installedStickerCount(info) == 0)
        // Remote-initiated uninstalls shouldn't echo back to Storage Service.
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
        db.read { tx in
            #expect(!stickerManager.isStickerPackInstalled(stickerPackInfo: info, transaction: tx))
            #expect(!stickerManager.installedStickerPacks(transaction: tx).contains { $0.packId == info.packId })
        }
    }

    @Test
    func mergeUninstalledWithNoLocalRecordInsertsTombstone() async throws {
        let info = randomPackInfo()
        let deletedAt = nowMs

        let needsUpdate = await merge(remoteUninstalled(info.packId, deletedAt: deletedAt))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(pack.isTombstone)
        #expect(!pack.isInstalled)
        #expect(pack.uninstalledAt == Int64(deletedAt))
        #expect(stickerDownloader.packFetchCount.get() == 0)
        db.read { tx in
            #expect(!stickerManager.isStickerPackSaved(stickerPackInfo: info, transaction: tx))
            #expect(!stickerManager.installedStickerPacks(transaction: tx).contains { $0.packId == info.packId })
        }
    }

    @Test
    func mergeNewerUninstallUpdatesTimestamp() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs)

        let newDeletedAt = nowMs + 5_000
        let needsUpdate = await merge(remoteUninstalled(info.packId, deletedAt: newDeletedAt))

        #expect(!needsUpdate)
        let pack = try #require(fetchPack(info))
        #expect(!pack.isInstalled)
        #expect(pack.uninstalledAt == Int64(newDeletedAt))
    }

    @Test
    func mergeOlderUninstallKeepsLocalTimestampAndNeedsUpdate() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs)

        let needsUpdate = await merge(remoteUninstalled(info.packId, deletedAt: nowMs - 1_000))

        // Local is newer, so Storage Service needs our version.
        #expect(needsUpdate)
        #expect(try #require(fetchPack(info)).uninstalledAt == Int64(nowMs))
    }

    @Test
    func mergeSameUninstallIsNoOp() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs)

        #expect(!(await merge(remoteUninstalled(info.packId, deletedAt: nowMs))))
        #expect(try #require(fetchPack(info)).uninstalledAt == Int64(nowMs))
    }

    @Test
    func mergeUninstallOverTombstoneUpdatesTimestamp() async throws {
        let info = randomPackInfo()
        _ = await merge(remoteUninstalled(info.packId, deletedAt: nowMs))

        let newDeletedAt = nowMs + 1_000
        #expect(!(await merge(remoteUninstalled(info.packId, deletedAt: newDeletedAt))))

        let pack = try #require(fetchPack(info))
        #expect(pack.isTombstone)
        #expect(pack.uninstalledAt == Int64(newDeletedAt))
        #expect(try packRowCount() == 1)
    }

    // MARK: - Local changes record pending updates

    @Test
    func localUninstallKeepsRowAndRecordsPendingUpdate() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        storageServiceManager.installedStickerPackIds = []

        await uninstallLocally(info, uninstalledAt: nowMs)

        let pack = try #require(fetchPack(info))
        #expect(!pack.isInstalled)
        #expect(pack.uninstalledAt == Int64(nowMs))
        #expect(storageServiceManager.installedStickerPackIds == [StickerPackId(packId: info.packId)])
    }

    @Test
    func remoteUninstallAfterMergeKeepsStorageServiceTimestamp() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        let deletedAt = nowMs - 1_000
        _ = await merge(remoteUninstalled(info.packId, deletedAt: deletedAt))

        // e.g. the `.remove` sync message arriving after the Storage Service merge.
        await db.awaitableWrite { tx in
            stickerManager.uninstallStickerPack(
                stickerPackInfo: info,
                wasLocallyInitiated: false,
                uninstalledAt: nowMs,
                transaction: tx,
            )
        }

        #expect(try #require(fetchPack(info)).uninstalledAt == Int64(deletedAt))
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func repeatedLocalUninstallIsNoOp() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 0)
        await uninstallLocally(info, uninstalledAt: nowMs - 1_000)
        storageServiceManager.installedStickerPackIds = []

        await uninstallLocally(info, uninstalledAt: nowMs)

        #expect(try #require(fetchPack(info)).uninstalledAt == Int64(nowMs - 1_000))
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func uninstallOfTombstoneIsNoOp() async throws {
        let info = randomPackInfo()
        let deletedAt = nowMs - 1_000
        _ = await merge(remoteUninstalled(info.packId, deletedAt: deletedAt))

        await uninstallLocally(info, uninstalledAt: nowMs)

        let pack = try #require(fetchPack(info))
        #expect(pack.isTombstone)
        #expect(pack.uninstalledAt == Int64(deletedAt))
        #expect(storageServiceManager.installedStickerPackIds.isEmpty)
    }

    @Test
    func localInstallRecordsPendingUpdateAndAppendsToEnd() async throws {
        let first = randomPackInfo()
        let second = randomPackInfo()
        await installLocally(first, sortOrder: 4)

        await db.awaitableWrite { tx in
            stickerManager.installStickerPack(
                stickerPack: packRecord(second),
                wasLocallyInitiated: true,
                transaction: tx,
            )
        }

        let pack = try #require(fetchPack(second))
        #expect(pack.isInstalled)
        #expect(pack.sortOrder == 5)
        #expect(storageServiceManager.installedStickerPackIds.contains(StickerPackId(packId: second.packId)))
    }

    @Test
    func reorderUpdatesSortOrderAndRecordsPendingUpdates() async throws {
        let infos = (0..<3).map { _ in randomPackInfo() }
        for (index, info) in infos.enumerated() {
            await installLocally(info, sortOrder: Int64(index))
        }
        storageServiceManager.installedStickerPackIds = []

        let reordered = [infos[2], infos[0], infos[1]]
        await db.awaitableWrite { tx in
            stickerManager.reorder(packInfos: reordered, transaction: tx)
        }

        let installedIds = db.read { tx in
            stickerManager.installedStickerPacks(transaction: tx).map(\.packId)
        }
        #expect(installedIds == reordered.map(\.packId))
        #expect(storageServiceManager.installedStickerPackIds == Set(infos.map { StickerPackId(packId: $0.packId) }))
    }

    // MARK: - Build record

    @Test
    func buildRecordForInstalledPack() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 9)

        let record = try #require(buildRecord(info.packId))
        #expect(record.packID == info.packId)
        #expect(record.packKey == info.packKey)
        #expect(record.position == 9)
        #expect(record.deletedAtTimestamp == 0)
    }

    @Test
    func buildRecordForUninstalledPackOmitsKeyAndPosition() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 9)
        await uninstallLocally(info, uninstalledAt: nowMs)

        let record = try #require(buildRecord(info.packId))
        #expect(record.packID == info.packId)
        #expect(record.packKey == nil)
        #expect(record.position == 0)
        #expect(record.deletedAtTimestamp == nowMs)
    }

    @Test
    func buildRecordForTombstone() async throws {
        let info = randomPackInfo()
        _ = await merge(remoteUninstalled(info.packId, deletedAt: nowMs))

        let record = try #require(buildRecord(info.packId))
        #expect(record.packID == info.packId)
        #expect(record.packKey == nil)
        #expect(record.deletedAtTimestamp == nowMs)
    }

    @Test
    func buildRecordForMissingOrSavedOnlyPackIsNil() async throws {
        #expect(buildRecord(Randomness.generateRandomBytes(16)) == nil)

        // Saved but never installed or uninstalled.
        let info = randomPackInfo()
        await db.awaitableWrite { tx in
            var pack = packRecord(info)
            pack.insert(tx: tx)
        }
        #expect(buildRecord(info.packId) == nil)
    }

    @Test
    func buildThenMergeRoundTripsOnAnotherDevice() async throws {
        let info = randomPackInfo()
        await installLocally(info, sortOrder: 6)
        let record = try #require(buildRecord(info.packId))

        let other = InstalledStickerPackStorageServiceTest()
        _ = await other.merge(record)

        let pack = try await other.waitForPack(info) { $0.isInstalled }
        #expect(pack.sortOrder == 6)
        #expect(pack.packKey == info.packKey)
    }

    // MARK: - Expiration

    @Test
    func expirationJobDeletesOnlyExpiredUninstalledPacks() async throws {
        let job = expirationJob()
        let uninstalled = randomPackInfo()
        let installed = randomPackInfo()
        await installLocally(uninstalled, sortOrder: 0)
        await installLocally(installed, sortOrder: 1)
        await uninstallLocally(uninstalled, uninstalledAt: nowMs)
        storageServiceManager.installedStickerPackIds = []

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        #expect(next.packId == uninstalled.packId)
        #expect(job.expirationDate(ofElement: next) == now.addingTimeInterval(InstalledStickerPackExpirationJob.uninstalledAtExpiresAt))

        await db.awaitableWrite { tx in job.deleteExpiredElement(next, tx: tx) }

        #expect(fetchPack(uninstalled) == nil)
        #expect(try #require(fetchPack(installed)).isInstalled)
        db.read { tx in #expect(job.nextExpiringElement(tx: tx) == nil) }
        // Deleting the row should also delete the remote record.
        #expect(storageServiceManager.installedStickerPackIds == [StickerPackId(packId: uninstalled.packId)])
        #expect(buildRecord(uninstalled.packId) == nil)
    }

    @Test
    func expirationJobDeletesTombstones() async throws {
        let job = expirationJob()
        let info = randomPackInfo()
        _ = await merge(remoteUninstalled(info.packId, deletedAt: nowMs))

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        await db.awaitableWrite { tx in job.deleteExpiredElement(next, tx: tx) }

        #expect(fetchPack(info) == nil)
    }

    @Test
    func expirationJobReturnsOldestFirst() async throws {
        let job = expirationJob()
        let older = randomPackInfo()
        let newer = randomPackInfo()
        _ = await merge(remoteUninstalled(newer.packId, deletedAt: nowMs))
        _ = await merge(remoteUninstalled(older.packId, deletedAt: nowMs - 1_000))

        let next = try #require(db.read { tx in job.nextExpiringElement(tx: tx) })
        #expect(next.packId == older.packId)
    }

    // MARK: - Fetching

    @Test
    func installedAndUninstalledExcludesSavedOnlyPacks() async throws {
        let installed = randomPackInfo()
        let uninstalled = randomPackInfo()
        let savedOnly = randomPackInfo()
        let tombstone = randomPackInfo()
        await installLocally(installed, sortOrder: 0)
        await installLocally(uninstalled, sortOrder: 1)
        await uninstallLocally(uninstalled, uninstalledAt: nowMs)
        await db.awaitableWrite { tx in
            var pack = packRecord(savedOnly)
            pack.insert(tx: tx)
        }
        _ = await merge(remoteUninstalled(tombstone.packId, deletedAt: nowMs))

        let packIds = Set(db.read { tx in
            stickerManager.fetchAllInstalledAndUninstalledStickers(tx: tx).map(\.packId)
        })
        #expect(packIds == Set([installed.packId, uninstalled.packId, tombstone.packId]))
    }

    @Test
    func installedPacksAreSortedBySortOrder() async throws {
        let infos = (0..<3).map { _ in randomPackInfo() }
        await installLocally(infos[0], sortOrder: 2)
        await installLocally(infos[1], sortOrder: 0)
        await installLocally(infos[2], sortOrder: 1)

        let packIds = db.read { tx in stickerManager.installedStickerPacks(transaction: tx).map(\.packId) }
        #expect(packIds == [infos[1].packId, infos[2].packId, infos[0].packId])
    }

    @Test()
    func defaultPackTombstoneIsNotConsideredSaved() async throws {
        let info = try #require(DefaultStickerPack.packsToAutoInstall.first)

        _ = await merge(remoteUninstalled(info.packId, deletedAt: nowMs))

        // A keyless tombstone must not block the default pack download.
        db.read { tx in
            #expect(!stickerManager.isStickerPackSaved(stickerPackInfo: info, transaction: tx))
        }
    }

    // MARK: - Helpers

    private var now: Date {
        clock.get()
    }

    private var nowMs: UInt64 {
        now.ows_millisecondsSince1970
    }

    private func expirationJob() -> InstalledStickerPackExpirationJob {
        InstalledStickerPackExpirationJob(
            dateProvider: { [clock] in clock.get() },
            db: db,
            stickerPackStore: stickerPackStore,
            storageServiceManager: storageServiceManager,
        )
    }

    /// Merges the record, then runs any downloads it queued. The account is
    /// unregistered, so the `downloadPendingStickerPacks` call that the merge
    /// schedules returns early and doesn't fetch the default packs.
    private func merge(_ record: StorageServiceProtoInstalledStickerPackRecord) async -> Bool {
        let needsUpdate = await db.awaitableWrite { tx in
            switch recordUpdater.mergeRecord(record, transaction: tx) {
            case .merged(let needsUpdate, _, _):
                return needsUpdate
            case .invalid:
                Issue.record("Unexpected invalid merge")
                return false
            }
        }
        do {
            try await stickerManager.runQueuedStickerPackDownloads()
        } catch {
            Issue.record("Queued sticker pack downloads failed: \(error)")
        }
        return needsUpdate
    }

    private func buildRecord(_ packId: Data) -> StorageServiceProtoInstalledStickerPackRecord? {
        db.read { tx in
            recordUpdater.buildRecord(for: StickerPackId(packId: packId), unknownFields: nil, transaction: tx)
        }
    }

    private func remoteInstalled(_ info: StickerPackInfo, position: UInt32) -> StorageServiceProtoInstalledStickerPackRecord {
        var builder = StorageServiceProtoInstalledStickerPackRecord.builder()
        builder.setPackID(info.packId)
        builder.setPackKey(info.packKey)
        builder.setPosition(position)
        return builder.buildInfallibly()
    }

    /// Uninstalled packs don't carry a pack key or position.
    private func remoteUninstalled(_ packId: Data, deletedAt: UInt64) -> StorageServiceProtoInstalledStickerPackRecord {
        var builder = StorageServiceProtoInstalledStickerPackRecord.builder()
        builder.setPackID(packId)
        builder.setDeletedAtTimestamp(deletedAt)
        return builder.buildInfallibly()
    }

    private func installLocally(_ info: StickerPackInfo, sortOrder: Int64) async {
        await db.awaitableWrite { tx in
            stickerManager.installStickerPack(stickerPack: packRecord(info), wasLocallyInitiated: false, transaction: tx)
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

    private func installedStickerCount(_ info: StickerPackInfo) -> Int {
        db.read { tx in
            guard let pack = stickerManager.fetchStickerPack(stickerPackInfo: info, transaction: tx) else { return 0 }
            return stickerManager.installedStickers(forStickerPack: pack, verifyExists: false, transaction: tx).count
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

private class StickerPackRecordingStorageServiceManager: FakeStorageServiceManager {
    var installedStickerPackIds = Set<StickerPackId>()

    override func recordPendingUpdates(installedStickerPackIds: [StickerPackId]) {
        self.installedStickerPackIds.formUnion(installedStickerPackIds)
    }
}
