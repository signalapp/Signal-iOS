//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient

public enum LocalFileBackupExportJobStage: String, OWSSequentialProgressStep {
    /// Steps related to making sure we have all metadata for attachments
    case attachmentMetadataPrep
    /// Steps related to exporting the Backup file.
    case backupFileExport
    /// Steps related to copying attachments to disk.
    case attachmentCopy

    public var progressUnitCount: UInt64 {
        // Callers are only interested in the progress through a given stage,
        // note relative to other stages. Use a large value here so the progress
        // through a given stage can be granular.
        return 1000
    }
}

public enum LocalFileBackupExportJobMode: CustomStringConvertible {
    case manual
    case bgProcessingTask

    public var description: String {
        switch self {
        case .manual: "Manual"
        case .bgProcessingTask: "BGProcessingTask"
        }
    }
}

// MARK: -

class LocalFileBackupExportJob {
    private let accountKeyStore: AccountKeyStore
    private let backupArchiveManager: BackupArchiveManager
    private let db: DB
    private let logger: PrefixedLogger
    private let tsAccountManager: TSAccountManager
    private let localFileBackupAttachmentMetadataManager: LocalFileBackupAttachmentMetadataManager
    private let localFileBackupManager: LocalFileBackupManager
    private let securityScopedBookmarkAccess: SecurityScopedBookmarkAccess
    private let localFileBackupExportJobStore: LocalFileBackupExportJobStore
    private let localFileBackupStore: LocalFileBackupStore

    init(
        accountKeyStore: AccountKeyStore,
        backupArchiveManager: BackupArchiveManager,
        db: DB,
        tsAccountManager: TSAccountManager,
        localFileBackupAttachmentMetadataManager: LocalFileBackupAttachmentMetadataManager,
        localFileBackupManager: LocalFileBackupManager,
        securityScopedBookmarkAccess: SecurityScopedBookmarkAccess,
        localFileBackupExportJobStore: LocalFileBackupExportJobStore,
        localFileBackupStore: LocalFileBackupStore,
    ) {
        self.accountKeyStore = accountKeyStore
        self.backupArchiveManager = backupArchiveManager
        self.db = db
        self.logger = PrefixedLogger(prefix: "[LocalFileBackups][ExportJob]")
        self.tsAccountManager = tsAccountManager
        self.localFileBackupAttachmentMetadataManager = localFileBackupAttachmentMetadataManager
        self.localFileBackupManager = localFileBackupManager
        self.securityScopedBookmarkAccess = securityScopedBookmarkAccess
        self.localFileBackupExportJobStore = localFileBackupExportJobStore
        self.localFileBackupStore = localFileBackupStore
    }

    // MARK: -

    func run(
        mode: LocalFileBackupExportJobMode,
        resumptionPoint: LocalFileBackupExportJobStore.ResumptionPoint?,
        progress: OWSSequentialProgressRootSink<LocalFileBackupExportJobStage>,
    ) async throws {
        try await _run(
            mode: mode,
            resumptionPoint: resumptionPoint,
            progress: progress,
        )
    }

    private func _run(
        mode: LocalFileBackupExportJobMode,
        resumptionPoint: LocalFileBackupExportJobStore.ResumptionPoint?,
        progress: OWSSequentialProgressRootSink<LocalFileBackupExportJobStage>,
    ) async throws {
        let localIdentifiers = tsAccountManager.localIdentifiersWithMaybeSneakyTransaction
        guard let localIdentifiers else {
            throw OWSAssertionError("never registered")
        }
        let aep = db.read { tx in
            return accountKeyStore.getAccountEntropyPool(tx: tx)
        }
        guard let aep else {
            throw OWSAssertionError("missing account entropy pool")
        }

        let backupKey = MessageRootBackupKey(accountEntropyPool: aep, aci: localIdentifiers.aci)

        do {
            let localFileBackupAttachmentCollector = LocalFileBackupAttachmentCollector()

            logger.info("Starting. Resumption point: \(resumptionPoint as Optional)")

            guard let resolvedURL = try localFileBackupManager.getSavedSecurityScopedBookmark(type: .archive) else {
                throw OWSAssertionError("No local file backup location bookmark data stored")
            }

            let hasAccess = securityScopedBookmarkAccess.startAccessToSecurityScopedBookmark(url: resolvedURL)
            guard hasAccess else {
                throw LocalFileBackupError.unableToAccessLocalFile(.noAccess)
            }

            defer {
                securityScopedBookmarkAccess.stopAccessToSecurityScopedBookmark(url: resolvedURL)
            }

            let backupsRootDirectory = LocalFileBackupManager.FileStructure.rootDirectoryInFileLocation(resolvedURL)
            /// Nil if attachments were already copied in a previous run.
            let currentDirectoryName: String?
            let backupDate: Date
            let backupSizeBytes: UInt64

            switch resumptionPoint {
            case nil:
                logger.info("Ensuring attachment metadata exists...")
                try await localFileBackupAttachmentMetadataManager.ensureAttachmentMetadataExists(
                    progressSink: progress.child(for: .attachmentMetadataPrep),
                )

                logger.info("Exporting backup...")
                let metadata = try await backupArchiveManager.exportEncryptedBackup(
                    localIdentifiers: localIdentifiers,
                    backupPurpose: .localExport(key: backupKey, attachmentCollector: localFileBackupAttachmentCollector),
                    progress: progress.child(for: .backupFileExport),
                    logger: logger,
                )

                logger.info("Queueing local attachments for export...")
                // Clear any export records left behind by a previous cancelled/failed run,
                // so this backup's manifest only reflects attachments queued for it.
                await db.awaitableWrite { tx in
                    localFileBackupStore.deleteAllExportRecords(tx: tx)
                }
                try await localFileBackupManager.queueLocalBackupAttachmentsForExport(
                    localFileBackupAttachmentCollector: localFileBackupAttachmentCollector,
                )

                logger.info("Copying local backup to disk...")
                let currentBackupDirectoryName = try await localFileBackupManager.copyBackupToDisk(
                    backupTempFileURL: metadata.fileUrl,
                    messageRootBackupKey: backupKey,
                    localBackupURL: resolvedURL,
                )
                currentDirectoryName = currentBackupDirectoryName
                backupDate = metadata.exportStartDate
                backupSizeBytes = UInt64(safeCast: metadata.encryptedDataLength) + metadata.localAttachmentByteSize

                await db.awaitableWrite { tx in
                    localFileBackupExportJobStore.setReachedResumptionPoint(
                        .postBackupFileCopy(directoryName: currentBackupDirectoryName, backupDate: backupDate, backupSizeBytes: backupSizeBytes),
                        tx: tx,
                    )
                }
            case .postBackupFileCopy(let directoryName, let resumedBackupDate, let resumedBackupSizeBytes):
                await performWithDummyProgress(progress.child(for: .attachmentMetadataPrep), work: {})
                await performWithDummyProgress(progress.child(for: .backupFileExport), work: {})
                currentDirectoryName = directoryName
                backupDate = resumedBackupDate
                backupSizeBytes = resumedBackupSizeBytes
            case .postAttachmentCopy(let resumedBackupDate, let resumedBackupSizeBytes):
                await performWithDummyProgress(progress.child(for: .attachmentMetadataPrep), work: {})
                await performWithDummyProgress(progress.child(for: .backupFileExport), work: {})
                await performWithDummyProgress(progress.child(for: .attachmentCopy), work: {})
                currentDirectoryName = nil
                backupDate = resumedBackupDate
                backupSizeBytes = resumedBackupSizeBytes
            }

            if let currentDirectoryName {
                logger.info("Copying attachments to disk...")
                try await localFileBackupManager.writeQueuedAttachmentsToDisk(
                    backupsRootDirectory: backupsRootDirectory,
                    currentBackupDirectoryName: currentDirectoryName,
                    progress: progress.child(for: .attachmentCopy),
                    onComplete: { tx in
                        // Same transaction as clearing the export queue: once the queue is
                        // empty, a resume must skip straight to cleanup rather than re-run
                        // the copy (which would overwrite the manifest with an empty one).
                        localFileBackupExportJobStore.setReachedResumptionPoint(
                            .postAttachmentCopy(backupDate: backupDate, backupSizeBytes: backupSizeBytes),
                            tx: tx,
                        )
                    },
                )
            } else {
                logger.info("Attachments already copied; skipping to cleanup.")
            }

            logger.info("Cleaning up orphaned attachments and old backups...")
            try await localFileBackupManager.cleanUpOldBackupsAndOrphanedAttachments(backupsRootDirectory: backupsRootDirectory)

            await db.awaitableWrite { tx in
                // Only record the backup once attachments are copied and old backups pruned.
                localFileBackupStore.setLastBackupDetails(date: backupDate, backupSizeBytes: backupSizeBytes, tx: tx)
                localFileBackupExportJobStore.setReachedResumptionPoint(nil, tx: tx)
            }
            logger.info("Done!")
        } catch let error as CancellationError {
            await db.awaitableWrite { tx in
                localFileBackupExportJobStore.setReachedResumptionPoint(nil, tx: tx)
            }
            logger.warn("Cancelled!")
            throw error
        } catch LocalFileBackupError.unableToAccessLocalFile(let reason) {
            await db.awaitableWrite { tx in
                localFileBackupExportJobStore.setReachedResumptionPoint(nil, tx: tx)
                switch mode {
                case .bgProcessingTask:
                    self.localFileBackupStore.incrementBackgroundLocalFileBackupErrorCount(tx: tx)
                case .manual:
                    self.localFileBackupStore.incrementInteractiveLocalFileBackupErrorCount(tx: tx)
                }

                switch reason {
                case .stale, .missing, .failedToResolveBookmark, .trashed:
                    logger.error("Unable to export local file backup (\(reason))")
                    // Prompt the user to pick a new backup location on next load of the chat list.
                    localFileBackupManager.setChooseNewLocalBackupLocation(tx: tx)
                case .noAccess:
                    logger.error("Unable to export local file backup (no access)")
                }
            }
            throw LocalFileBackupError.unableToAccessLocalFile(reason)
        } catch let error {
            await db.awaitableWrite { tx in
                localFileBackupExportJobStore.setReachedResumptionPoint(nil, tx: tx)
                switch mode {
                case .bgProcessingTask:
                    self.localFileBackupStore.incrementBackgroundLocalFileBackupErrorCount(tx: tx)
                case .manual:
                    self.localFileBackupStore.incrementInteractiveLocalFileBackupErrorCount(tx: tx)
                }
            }
            logger.warn("Failed! \(error)")
            throw error
        }
    }

    /// Run the given block, which does not itself track progress, and complete
    /// the given "dummy" progress when the block is complete.
    private func performWithDummyProgress(
        _ progress: OWSProgressSink,
        work: () async throws -> Void,
    ) async rethrows {
        try await work()

        progress.addSource(withLabel: "", unitCount: 1).complete()
    }
}
