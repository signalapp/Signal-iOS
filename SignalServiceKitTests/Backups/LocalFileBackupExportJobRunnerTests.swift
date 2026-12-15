//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Testing
@testable import LibSignalClient
@testable import SignalServiceKit

struct LocalFileBackupExportJobRunnerTests {
    private let jobRunner: LocalFileBackupExportJobRunner
    private let db: DB = InMemoryDB()
    private let backupsURL: URL
    private let backupExportLock: BackupExportLock
    private let localFileBackupExportJobStore: LocalFileBackupExportJobStore
    private let localFileBackupAttachmentMetadataManager: LocalFileBackupAttachmentMetadataManager
    private let localFileBackupManager: LocalFileBackupManager

    init() {
        self.backupExportLock = BackupExportLock()
        let dateProvider = { Date() }

        let localFileBackupStore = LocalFileBackupStore()
        db.write { tx in
            localFileBackupStore.storeArchiveBookmarkData(bookmarkData: SecurityScopedBookmark(rawValue: Data()), tx: tx)
        }

        backupsURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let securityScopedBookmark = SecurityScopedBookmarkAccessMock(hasAccess: true, url: backupsURL)

        let attachmentStore = AttachmentStore()
        let localFileBackupAttachmentMetadataStore = LocalFileBackupAttachmentMetadataStore()
        self.localFileBackupAttachmentMetadataManager = LocalFileBackupAttachmentMetadataManager(
            attachmentStore: attachmentStore,
            db: db,
            metadataStore: localFileBackupAttachmentMetadataStore,
        )
        self.localFileBackupManager = LocalFileBackupManager(
            appReadiness: AppReadinessMock(),
            db: db,
            dateProvider: dateProvider,
            attachmentStore: attachmentStore,
            attachmentValidator: AttachmentContentValidatorMock(),
            orphanedAttachmentCleaner: OrphanedAttachmentCleanerImpl(dateProvider: dateProvider, db: db),
            localFileBackupAttachmentMetadataStore: localFileBackupAttachmentMetadataStore,
            localFileBackupStore: localFileBackupStore,
            securityScopedBookmarkAccess: securityScopedBookmark,
            restoreProgress: LocalFileBackupAttachmentRestoreProgress(),
        )

        self.localFileBackupExportJobStore = LocalFileBackupExportJobStore()

        let mockTSAccountManager = MockTSAccountManager()
        mockTSAccountManager.localIdentifiersMock = { .forUnitTests }

        let accountKeyStore = AccountKeyStore(backupSettingsStore: BackupSettingsStore())
        let aep = AccountEntropyPool()
        db.write { tx in
            accountKeyStore.setAccountEntropyPool(aep, tx: tx)
        }

        self.jobRunner = LocalFileBackupExportJobRunnerImpl(
            localFileBackupExportJob: .init(
                accountKeyStore: accountKeyStore,
                backupArchiveManager: BackupArchiveManagerMock(),
                db: db,
                tsAccountManager: MockTSAccountManager(),
                localFileBackupAttachmentMetadataManager: localFileBackupAttachmentMetadataManager,
                localFileBackupManager: localFileBackupManager,
                securityScopedBookmarkAccess: securityScopedBookmark,
                localFileBackupExportJobStore: localFileBackupExportJobStore,
                localFileBackupStore: localFileBackupStore,
            ),
            localFileBackupExportJobStore: localFileBackupExportJobStore,
            db: db,
            backupExportLock: backupExportLock,
        )
    }

    @Test
    func localFileBackup_happyPath() async throws {
        _ = await self.jobRunner.startIfNecessary(mode: .manual).result

        let backupsRootDirectory = LocalFileBackupManager.FileStructure.rootDirectoryInFileLocation(backupsURL)
        #expect(FileManager.default.fileExists(atPath: backupsRootDirectory.path))
    }

    @Test
    func localFileBackup_resumedAfterCopy() async throws {
        let currentBackupDir = LocalFileBackupManager.FileStructure.backupDirectory(date: Date())
        let backupsRootDir = LocalFileBackupManager.FileStructure.rootDirectoryInFileLocation(backupsURL)
        try FileManager.default.createDirectory(
            at: backupsRootDir.appendingPathComponent(currentBackupDir),
            withIntermediateDirectories: true,
        )

        // Put attachments in the queue as if we made a backup then paused.
        let mockAttachment1 = try LocalFileBackupTestSupport.makeMockAttachmentWithRealFile()
        let mockAttachment2 = try LocalFileBackupTestSupport.makeMockAttachmentWithRealFile()

        let (id1, id2) = db.write { tx in
            let id1 = LocalFileBackupTestSupport.insertMockAttachment(mockAttachment1, tx: tx)
            let id2 = LocalFileBackupTestSupport.insertMockAttachment(mockAttachment2, tx: tx)
            return (id1, id2)
        }

        try await localFileBackupAttachmentMetadataManager.ensureAttachmentMetadataExists(progressSink: nil)

        let localFileBackupAttachmentCollector = LocalFileBackupAttachmentCollector()
        localFileBackupAttachmentCollector.append(id: id1)
        localFileBackupAttachmentCollector.append(id: id2)

        try await localFileBackupManager.queueLocalBackupAttachmentsForExport(localFileBackupAttachmentCollector: localFileBackupAttachmentCollector)

        // Seed the store with a resumption point
        await db.awaitableWrite { tx in
            localFileBackupExportJobStore.setReachedResumptionPoint(.postBackupFileCopy(directoryName: currentBackupDir, backupDate: Date(), backupSizeBytes: 0), tx: tx)
        }

        _ = await jobRunner.resumeIfNecessary()?.result

        let backupsRootDirectory = LocalFileBackupManager.FileStructure.rootDirectoryInFileLocation(backupsURL)
        #expect(FileManager.default.fileExists(atPath: backupsRootDirectory.path))

        let filesUrl = backupsRootDirectory.appendingPathComponent(LocalFileBackupManager.FileStructure.attachmentDirectory.rawValue)
        #expect(FileManager.default.fileExists(atPath: filesUrl.path))
        let contents = try FileManager.default.contentsOfDirectory(atPath: filesUrl.path)
        #expect(!contents.isEmpty)
    }

    @Test
    func localFileBackup_resumedAfterAttachmentCopy() async throws {
        // Mock the state if we were terminated after attachments were copied, the manifest
        // was written, and the export queue was cleared, but before cleanup finished.
        let currentBackupDir = LocalFileBackupManager.FileStructure.backupDirectory(date: Date())
        let backupsRootDir = LocalFileBackupManager.FileStructure.rootDirectoryInFileLocation(backupsURL)
        let currentBackupURL = backupsRootDir.appendingPathComponent(currentBackupDir)
        try FileManager.default.createDirectory(at: currentBackupURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: backupsURL) }

        let filesDir = backupsRootDir.appendingPathComponent(LocalFileBackupManager.FileStructure.attachmentDirectory.rawValue)
        func writeMediaFile(_ mediaName: String) throws -> URL {
            let subdir = filesDir.appendingPathComponent(LocalFileBackupAttachmentNaming.subdirectoryName(mediaName: mediaName))
            try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
            let url = subdir.appendingPathComponent(mediaName)
            try Data("attachment".utf8).write(to: url)
            return url
        }

        let referencedMediaName = Randomness.generateRandomBytes(32).hexadecimalString
        let orphanMediaName = Randomness.generateRandomBytes(32).hexadecimalString
        let referencedFile = try writeMediaFile(referencedMediaName)
        let orphanFile = try writeMediaFile(orphanMediaName)

        var frame = LocalBackupProto_FilesFrame()
        frame.item = .mediaName(referencedMediaName)
        let manifestData = try frame.serializedData().prefixedWithVarintLength()
        let manifestURL = currentBackupURL.appendingPathComponent(LocalFileBackupManager.FileStructure.attachmentDirectory.rawValue)
        try manifestData.write(to: manifestURL)

        // Export queue is empty
        #expect(db.read { tx in LocalFileBackupStore().exportRecordsCount(tx: tx) } == 0)

        let backupDate = Date(millisecondsSince1970: 1_700_000_000_000)
        let backupSizeBytes: UInt64 = 1234
        await db.awaitableWrite { tx in
            localFileBackupExportJobStore.setReachedResumptionPoint(
                .postAttachmentCopy(backupDate: backupDate, backupSizeBytes: backupSizeBytes),
                tx: tx,
            )
        }

        _ = await jobRunner.resumeIfNecessary()?.result

        // The manifest from the earlier run is untouched (not replaced with an empty one).
        #expect(try Data(contentsOf: manifestURL) == manifestData)

        // Cleanup ran against the intact manifest: referenced attachment kept, orphan removed.
        #expect(FileManager.default.fileExists(atPath: referencedFile.path))
        #expect(!FileManager.default.fileExists(atPath: orphanFile.path))

        // The backup was recorded and the resumption point cleared.
        let (lastBackupDetails, resumptionPoint) = db.read { tx in
            (
                LocalFileBackupStore().lastBackupDetails(tx: tx),
                localFileBackupExportJobStore.lastReachedResumptionPoint(tx: tx),
            )
        }
        #expect(lastBackupDetails?.date == backupDate)
        #expect(lastBackupDetails?.backupTotalSizeBytes == backupSizeBytes)
        #expect(resumptionPoint == nil)
    }

    @Test
    func localFileBackup_errorIfRemoteIsRunning() async throws {
        // Claim the lock as a remote backup.
        let claim = backupExportLock.tryClaim(asHolder: .remote, start: {
            return Task {}
        })
        #expect({
            if case .claimed = claim { return true }
            return false
        }())

        await #expect(throws: BackupExportLockError.remoteBackupInProgress.self) {
            try await self.jobRunner.startIfNecessary(mode: .manual).value
        }

        // Unblock the remote backup.
        backupExportLock.release(holder: .remote)

        _ = await self.jobRunner.startIfNecessary(mode: .manual).result
        let backupsRootDirectory = LocalFileBackupManager.FileStructure.rootDirectoryInFileLocation(backupsURL)
        #expect(FileManager.default.fileExists(atPath: backupsRootDirectory.path))
    }

}
