//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB
import LibSignalClient

public enum BackupImportError: Error {
    case unsupportedVersion
}

public class BackupArchiveManagerImpl: BackupArchiveManager {
    public enum Constants {
        fileprivate static let keyValueStoreRestoreStateKey = "keyValueStoreRestoreStateKey"
        fileprivate static let keyValueStoreEstimatedSizeKey = "keyValueStoreEstimatedSizeKey"
        fileprivate static let keyValueStoreNeedForwardSecrecyTokenFetchKey = "keyValueStoreNeedForwardSecrecyTokenFetchKey"

        public static let supportedBackupVersion: UInt64 = 1

        /// The ratio of frames processed for which to sample memory.
        fileprivate static let memorySamplerFrameRatio: Float = BuildFlags.Backups.detailedBenchLogging ? 0.001 : 0
    }

    private class NotImplementedError: Error {}
    private class BackupError: Error {}

    private let accountDataArchiver: BackupArchiveAccountDataArchiver
    private let adHocCallArchiver: BackupArchiveAdHocCallArchiver
    private let appVersion: AppVersion
    private let attachmentDownloadManager: AttachmentDownloadManager
    private let attachmentUploadManager: AttachmentUploadManager
    private let avatarFetcher: BackupArchiveAvatarFetcher
    private let backupArchiveErrorStore: BackupArchiveErrorStore
    private let backupAttachmentCoordinator: BackupAttachmentCoordinator
    private let backupAttachmentUploadEraStore: BackupAttachmentUploadEraStore
    private let backupNonceMetadataStore: BackupNonceMetadataStore
    private let backupRequestManager: BackupRequestManager
    private let backupSettingsStore: BackupSettingsStore
    private let backupStickerPackDownloadStore: StickerPackDownloadStore
    private let callLinkRecipientArchiver: BackupArchiveCallLinkRecipientArchiver
    private let chatArchiver: BackupArchiveChatArchiver
    private let chatFolderArchiver: BackupArchiveChatFolderArchiver
    private let chatItemArchiver: BackupArchiveChatItemArchiver
    private let contactRecipientArchiver: BackupArchiveContactRecipientArchiver
    private let databaseChangeObserver: DatabaseChangeObserver
    private let dateProvider: DateProvider
    private let dateProviderMonotonic: DateProviderMonotonic
    private let db: any DB
    private let disappearingMessagesExpirationJob: DisappearingMessagesExpirationJob
    private let distributionListRecipientArchiver: BackupArchiveDistributionListRecipientArchiver
    private let encryptedProtoStreamProvider: BackupArchiveEncryptedProtoStreamProvider
    private let favoriteStickerArchiver: BackupArchiveFavoriteStickerArchiver
    private let fullTextSearchIndexer: BackupArchiveFullTextSearchIndexer
    private let groupRecipientArchiver: BackupArchiveGroupRecipientArchiver
    private let hiddenStickerPackArchiver: BackupArchiveHiddenStickerPackArchiver
    private let installedStickerPackArchiver: BackupArchiveInstalledStickerPackArchiver
    private let jsonLinesStreamProvider: BackupArchiveJsonLinesStreamProvider
    private let kvStore: KeyValueStore
    private let libsignalNet: LibSignalClient.Net
    private let localStorage: AccountKeyStore
    private let localRecipientArchiver: BackupArchiveLocalRecipientArchiver
    private let logger: PrefixedLogger
    private let messagePipelineSupervisor: MessagePipelineSupervisor
    private let oversizeTextArchiver: BackupArchiveInlinedOversizeTextArchiver
    private let plaintextProtoStreamProvider: BackupArchivePlaintextProtoStreamProvider
    private let postFrameRestoreActionManager: BackupArchivePostFrameRestoreActionManager
    private let releaseNotesRecipientArchiver: BackupArchiveReleaseNotesRecipientArchiver
    private let remoteConfigManager: RemoteConfigManager
    private let tsAccountManager: TSAccountManager
    private let localFileBackupManager: LocalFileBackupManager

    init(
        accountDataArchiver: BackupArchiveAccountDataArchiver,
        adHocCallArchiver: BackupArchiveAdHocCallArchiver,
        appVersion: AppVersion,
        attachmentDownloadManager: AttachmentDownloadManager,
        attachmentUploadManager: AttachmentUploadManager,
        avatarFetcher: BackupArchiveAvatarFetcher,
        backupArchiveErrorStore: BackupArchiveErrorStore,
        backupAttachmentCoordinator: BackupAttachmentCoordinator,
        backupAttachmentUploadEraStore: BackupAttachmentUploadEraStore,
        backupNonceMetadataStore: BackupNonceMetadataStore,
        backupRequestManager: BackupRequestManager,
        backupSettingsStore: BackupSettingsStore,
        backupStickerPackDownloadStore: StickerPackDownloadStore,
        callLinkRecipientArchiver: BackupArchiveCallLinkRecipientArchiver,
        chatArchiver: BackupArchiveChatArchiver,
        chatFolderArchiver: BackupArchiveChatFolderArchiver,
        chatItemArchiver: BackupArchiveChatItemArchiver,
        contactRecipientArchiver: BackupArchiveContactRecipientArchiver,
        databaseChangeObserver: DatabaseChangeObserver,
        dateProvider: @escaping DateProvider,
        dateProviderMonotonic: @escaping DateProviderMonotonic,
        db: any DB,
        disappearingMessagesExpirationJob: DisappearingMessagesExpirationJob,
        distributionListRecipientArchiver: BackupArchiveDistributionListRecipientArchiver,
        encryptedProtoStreamProvider: BackupArchiveEncryptedProtoStreamProvider,
        favoriteStickerArchiver: BackupArchiveFavoriteStickerArchiver,
        fullTextSearchIndexer: BackupArchiveFullTextSearchIndexer,
        groupRecipientArchiver: BackupArchiveGroupRecipientArchiver,
        hiddenStickerPackArchiver: BackupArchiveHiddenStickerPackArchiver,
        installedStickerPackArchiver: BackupArchiveInstalledStickerPackArchiver,
        jsonLinesStreamProvider: BackupArchiveJsonLinesStreamProvider,
        libsignalNet: LibSignalClient.Net,
        localStorage: AccountKeyStore,
        localRecipientArchiver: BackupArchiveLocalRecipientArchiver,
        messagePipelineSupervisor: MessagePipelineSupervisor,
        oversizeTextArchiver: BackupArchiveInlinedOversizeTextArchiver,
        plaintextProtoStreamProvider: BackupArchivePlaintextProtoStreamProvider,
        postFrameRestoreActionManager: BackupArchivePostFrameRestoreActionManager,
        releaseNotesRecipientArchiver: BackupArchiveReleaseNotesRecipientArchiver,
        remoteConfigManager: RemoteConfigManager,
        tsAccountManager: TSAccountManager,
        localFileBackupManager: LocalFileBackupManager,
    ) {
        self.accountDataArchiver = accountDataArchiver
        self.appVersion = appVersion
        self.attachmentDownloadManager = attachmentDownloadManager
        self.attachmentUploadManager = attachmentUploadManager
        self.avatarFetcher = avatarFetcher
        self.backupArchiveErrorStore = backupArchiveErrorStore
        self.backupAttachmentCoordinator = backupAttachmentCoordinator
        self.backupAttachmentUploadEraStore = backupAttachmentUploadEraStore
        self.backupNonceMetadataStore = backupNonceMetadataStore
        self.backupRequestManager = backupRequestManager
        self.backupSettingsStore = backupSettingsStore
        self.backupStickerPackDownloadStore = backupStickerPackDownloadStore
        self.callLinkRecipientArchiver = callLinkRecipientArchiver
        self.chatArchiver = chatArchiver
        self.chatFolderArchiver = chatFolderArchiver
        self.chatItemArchiver = chatItemArchiver
        self.contactRecipientArchiver = contactRecipientArchiver
        self.databaseChangeObserver = databaseChangeObserver
        self.dateProvider = dateProvider
        self.dateProviderMonotonic = dateProviderMonotonic
        self.db = db
        self.disappearingMessagesExpirationJob = disappearingMessagesExpirationJob
        self.distributionListRecipientArchiver = distributionListRecipientArchiver
        self.encryptedProtoStreamProvider = encryptedProtoStreamProvider
        self.favoriteStickerArchiver = favoriteStickerArchiver
        self.fullTextSearchIndexer = fullTextSearchIndexer
        self.groupRecipientArchiver = groupRecipientArchiver
        self.hiddenStickerPackArchiver = hiddenStickerPackArchiver
        self.installedStickerPackArchiver = installedStickerPackArchiver
        self.jsonLinesStreamProvider = jsonLinesStreamProvider
        self.kvStore = KeyValueStore(collection: "MessageBackupManager")
        self.libsignalNet = libsignalNet
        self.localStorage = localStorage
        self.localRecipientArchiver = localRecipientArchiver
        self.logger = PrefixedLogger(prefix: "[Backups]")
        self.messagePipelineSupervisor = messagePipelineSupervisor
        self.oversizeTextArchiver = oversizeTextArchiver
        self.plaintextProtoStreamProvider = plaintextProtoStreamProvider
        self.postFrameRestoreActionManager = postFrameRestoreActionManager
        self.releaseNotesRecipientArchiver = releaseNotesRecipientArchiver
        self.remoteConfigManager = remoteConfigManager
        self.adHocCallArchiver = adHocCallArchiver
        self.tsAccountManager = tsAccountManager
        self.localFileBackupManager = localFileBackupManager
    }

    // MARK: - Remote backups

    public func downloadEncryptedBackup(
        backupAuth: BackupServiceAuth,
        progress: OWSProgressSink?,
        logger: PrefixedLogger,
    ) async throws -> URL {
        let metadata = try await backupRequestManager.fetchBackupRequestMetadata(auth: backupAuth, logger: logger)
        var source = LazyProgressSource(sink: progress, label: AttachmentDownloads.downloadProgressLabel)
        let tmpFileUrl = try await attachmentDownloadManager.downloadBackup(
            metadata: metadata,
            progressBlock: { source.handleUpdate($0) },
        )
        source.complete()

        // Once protos calm down, this can be enabled to warn/error on failed validation
        // try await validateBackup(localIdentifiers: localIdentifiers, fileUrl: tmpFileUrl)

        return tmpFileUrl
    }

    public func backupCdnInfo(
        backupAuth: BackupServiceAuth,
        logger: PrefixedLogger,
    ) async throws -> BackupCdnInfo {
        let metadata = try await backupRequestManager.fetchBackupRequestMetadata(auth: backupAuth, logger: logger)
        return try await attachmentDownloadManager.backupCdnInfo(metadata: metadata)
    }

    public func uploadEncryptedBackup(
        backupKey: MessageRootBackupKey,
        metadata: Upload.EncryptedBackupUploadMetadata,
        auth: ChatServiceAuth,
        progress: OWSProgressSink?,
        logger: PrefixedLogger,
    ) async throws -> Upload.Result<Upload.EncryptedBackupUploadMetadata> {
        try Task.checkCancellation()
        guard db.read(block: { tsAccountManager.registrationState(tx: $0).isPrimaryDevice }) == true else {
            throw OWSAssertionError("Backing up not on a registered primary!")
        }

        let backupAuth = try await backupRequestManager.fetchBackupServiceAuth(
            for: backupKey,
            localAci: backupKey.aci,
            auth: auth,
            logger: logger,
        )
        let form = try await backupRequestManager.fetchBackupUploadForm(
            backupByteLength: metadata.encryptedDataLength,
            auth: backupAuth,
            logger: logger,
        )
        let progressSource = progress?.addSource(
            withLabel: "upload",
            unitCount: UInt64(safeCast: metadata.encryptedDataLength),
        )
        let result = try await attachmentUploadManager.uploadBackup(
            localUploadMetadata: metadata,
            form: form,
            progressBlock: progressSource?.asProgressBlock() ?? { _ in },
        )
        progressSource?.complete()

        await db.awaitableWrite { tx in
            let backupFileSizeBytes: UInt64
            let backupMediaSizeBytes: UInt64
            switch backupSettingsStore.backupPlan(tx: tx) {
            case .paid, .paidExpiringSoon, .paidAsTester:
                backupFileSizeBytes = UInt64(safeCast: metadata.encryptedDataLength)
                backupMediaSizeBytes = metadata.remoteAttachmentByteSize
            case .free:
                backupFileSizeBytes = UInt64(safeCast: metadata.encryptedDataLength)
                backupMediaSizeBytes = 0
            case .disabled, .disabling:
                owsFailDebug("Shouldn't generate backup when backups is disabled", logger: logger)
                backupFileSizeBytes = 0
                backupMediaSizeBytes = 0
            }

            backupSettingsStore.setLastBackupDetails(
                date: metadata.exportStartDate,
                backupFileSizeBytes: backupFileSizeBytes,
                backupMediaSizeBytes: backupMediaSizeBytes,
                tx: tx,
            )

            if let nonceMetadata = metadata.nonceMetadata {
                backupNonceMetadataStore.setLastForwardSecrecyToken(
                    nonceMetadata.forwardSecrecyToken,
                    for: backupKey,
                    tx: tx,
                )
                backupNonceMetadataStore.setNextSecretMetadata(
                    nonceMetadata.nextSecretMetadata,
                    for: backupKey,
                    tx: tx,
                )
            }
        }

        return result
    }

    // MARK: - Export

    public func exportEncryptedBackup(
        localIdentifiers: LocalIdentifiers,
        backupPurpose: BackupExportPurpose,
        progress progressSink: OWSProgressSink?,
        logger: PrefixedLogger,
    ) async throws -> Upload.EncryptedBackupUploadMetadata {
        let attachmentByteCounter = BackupArchiveAttachmentByteCounter()
        let startDate = dateProvider()

        let localFileBackupAttachmentCollector: LocalFileBackupAttachmentCollector?
        let includedContentFilter: BackupArchive.IncludedContentFilter
        let purposeForLogging: String
        switch backupPurpose {
        case .remoteExport(let key, let chatAuth):
            localFileBackupAttachmentCollector = nil
            includedContentFilter = .remoteBackup
            purposeForLogging = "RemoteBackup"

            // If an SVRB restore has been scheduled, do this restore before continuing
            // with the remote backup.  This ensures the local and remote state are
            // consistent and avoids the possibility of a backup being created that
            // can't be recovered using the material in SVRB.
            if db.read(block: { needsRestoreFromSVRBBeforeRemoteExport(tx: $0) }) {
                do {
                    try await fetchRemoteSVRBForwardSecrecyToken(key: key, auth: chatAuth, logger: logger)
                } catch SVRBError.unrecoverable, SVRBError.incorrectRecoveryKey {
                    // SVRB has no data for our backup key. In the registration
                    // flow, a user could attempt a different backup key, but
                    // an error here means this key is no longer correct for
                    // whatever data is found (or not found) in SVRB. To avoid
                    // being stuck at this point, drop any next-secret metadata
                    // we hold for this key (which will start a new chain) and
                    // fall through.
                    logger.warn("SVRB has no data for our backup key, skipping restore and starting a new chain.")
                    await db.awaitableWrite { tx in
                        backupNonceMetadataStore.deleteNextSecretMetadata(tx: tx)
                    }
                } catch {
                    logger.warn("Encountered error restoring SVRB: \(error)")
                    throw error
                }

                await db.awaitableWrite { tx in
                    kvStore.writeValue(
                        false,
                        forKey: Constants.keyValueStoreNeedForwardSecrecyTokenFetchKey,
                        tx: tx,
                    )
                }
            }
        case .linkNsync:
            localFileBackupAttachmentCollector = nil
            includedContentFilter = .linkAndSync
            purposeForLogging = "LinkAndSync"
        case .localExport(_, let attachmentCollector):
            localFileBackupAttachmentCollector = attachmentCollector
            includedContentFilter = .remoteBackup
            purposeForLogging = "LocalFileBackup"
        }

        let encryptionMetadata = try await backupPurpose.deriveEncryptionMetadataWithSVRBIfNeeded(
            backupRequestManager: backupRequestManager,
            db: db,
            libsignalNet: libsignalNet,
            nonceStore: backupNonceMetadataStore,
        )

        let estimatedUncompressedSize = db.read { tx in
            return kvStore.fetchValue(
                UInt64.self,
                forKey: Constants.keyValueStoreEstimatedSizeKey,
                tx: tx,
            )
        }

        let metadata = try await _exportBackup(
            localIdentifiers: localIdentifiers,
            purposeForLogging: purposeForLogging,
            startDate: startDate,
            includedContentFilter: includedContentFilter,
            progressSink: progressSink,
            attachmentByteCounter: attachmentByteCounter,
            localFileBackupAttachmentCollector: localFileBackupAttachmentCollector,
            benchTitle: "Export encrypted Backup",
            openOutputStreamBlock: { exportProgress, tx in
                let (
                    protoOutputStream,
                    streamMetadataProvider,
                ) = try encryptedProtoStreamProvider.openEncryptedOutputFileStream(
                    startDate: startDate,
                    encryptionMetadata: encryptionMetadata,
                    exportProgress: exportProgress,
                    attachmentByteCounter: attachmentByteCounter,
                    estimatedUncompressedSize: estimatedUncompressedSize,
                    tx: tx,
                )

                return (
                    outputStream: protoOutputStream,
                    streamMetadataProvider: streamMetadataProvider,
                )
            },
        )

        await db.awaitableWrite { tx in
            kvStore.writeValue(
                UInt64(safeCast: metadata.uncompressedDataLength),
                forKey: Constants.keyValueStoreEstimatedSizeKey,
                tx: tx,
            )
        }

        try await self.validateEncryptedBackup(
            fileUrl: metadata.fileUrl,
            backupEncryptionKey: encryptionMetadata.encryptionKey,
            backupPurpose: backupPurpose.libsignalPurpose,
        )

        return metadata
    }

    public func exportPlaintextBackupForTakeout(
        localIdentifiers: LocalIdentifiers,
        attachmentCollector: LocalFileBackupAttachmentCollector?,
        progress progressSink: OWSProgressSink?,
    ) async throws -> URL {
        let attachmentByteCounter = BackupArchiveAttachmentByteCounter()
        let startDate = dateProvider()

        return try await _exportBackup(
            localIdentifiers: localIdentifiers,
            purposeForLogging: "PlaintextTakeout",
            startDate: startDate,
            includedContentFilter: .plaintextTakeout,
            progressSink: progressSink,
            attachmentByteCounter: attachmentByteCounter,
            localFileBackupAttachmentCollector: attachmentCollector,
            benchTitle: "Export plaintext Backup for takeout",
            openOutputStreamBlock: { exportProgress, _ in
                let (
                    jsonLinesOutputStream,
                    fileUrl,
                ) = try jsonLinesStreamProvider.openOutputFileStream(
                    exportProgress: exportProgress,
                )

                return (
                    outputStream: jsonLinesOutputStream,
                    streamMetadataProvider: { fileUrl },
                )
            },
        )
    }

#if TESTABLE_BUILD
    public func exportPlaintextBackupForTests(
        localIdentifiers: LocalIdentifiers,
    ) async throws -> URL {
        let attachmentByteCounter = BackupArchiveAttachmentByteCounter()
        let startDate = dateProvider()

        // For the integration tests, don't filter out any content. The premise
        // of the tests is to verify that round-tripping a Backup file is
        // idempotent.
        let includedContentFilter = BackupArchive.IncludedContentFilter(
            minExpirationTimeMs: 0,
            minRemainingTimeUntilExpirationMs: 0,
            shouldTombstoneViewOnce: false,
        )

        return try await _exportBackup(
            localIdentifiers: localIdentifiers,
            purposeForLogging: "Tests",
            startDate: startDate,
            includedContentFilter: includedContentFilter,
            progressSink: nil,
            attachmentByteCounter: attachmentByteCounter,
            localFileBackupAttachmentCollector: nil,
            benchTitle: "Export plaintext Backup",
            openOutputStreamBlock: { exportProgress, tx in
                let (
                    outputProtoStream,
                    fileUrl,
                ) = try plaintextProtoStreamProvider.openPlaintextOutputFileStream(
                    exportProgress: exportProgress,
                )

                return (
                    outputStream: outputProtoStream,
                    streamMetadataProvider: { fileUrl },
                )
            },
        )
    }
#endif

    private func _exportBackup<OutputStreamMetadata>(
        localIdentifiers: LocalIdentifiers,
        purposeForLogging: String,
        startDate: Date,
        includedContentFilter: BackupArchive.IncludedContentFilter,
        progressSink: OWSProgressSink?,
        attachmentByteCounter: BackupArchiveAttachmentByteCounter,
        localFileBackupAttachmentCollector: LocalFileBackupAttachmentCollector?,
        benchTitle: String,
        openOutputStreamBlock: (
            BackupArchiveExportProgress?,
            DBReadTransaction,
        ) throws -> (
            outputStream: BackupArchiveOutputStream,
            streamMetadataProvider: () throws -> OutputStreamMetadata,
        ),
    ) async throws -> OutputStreamMetadata {
        let prepareOversizeTextAttachmentsProgressSink: OWSProgressSink?
        let exportProgress: BackupArchiveExportProgress?
        if let progressSink {
            prepareOversizeTextAttachmentsProgressSink = progressSink.addChild(
                withLabel: "Export Backup: Oversize Text Attachments",
                unitCount: 5,
            )
            exportProgress = .prepare(
                sink: progressSink.addChild(
                    withLabel: "Export Backup: Export Frames",
                    unitCount: 95,
                ),
                db: db,
            )
        } else {
            prepareOversizeTextAttachmentsProgressSink = nil
            exportProgress = nil
        }

        await oversizeTextArchiver.populateTableIncrementally(progress: prepareOversizeTextAttachmentsProgressSink)

        // Before we export, we need to make sure we have an MRBK – the export
        // will refetch this, and throw if it's missing.
        _ = await db.awaitableWrite { tx in
            localStorage.getOrGenerateMediaRootBackupKey(tx: tx)
        }

        return try db.read { tx in
            let outputStreamMetadata = try BenchMemory(
                title: benchTitle,
                memorySamplerRatio: Constants.memorySamplerFrameRatio,
                logInProduction: true,
            ) { memorySampler -> OutputStreamMetadata in
                let outputStream: BackupArchiveOutputStream
                let outputStreamMetadataProvider: () throws -> OutputStreamMetadata
                do {
                    (
                        outputStream,
                        outputStreamMetadataProvider,
                    ) = try openOutputStreamBlock(exportProgress, tx)
                } catch {
                    logger.error("Failed to open output stream! \(error)")
                    throw error
                }

                try self._exportBackup(
                    outputStream: outputStream,
                    localIdentifiers: localIdentifiers,
                    purposeForLogging: purposeForLogging,
                    startDate: startDate,
                    attachmentByteCounter: attachmentByteCounter,
                    includedContentFilter: includedContentFilter,
                    currentAppVersion: appVersion.currentAppVersion,
                    firstAppVersion: appVersion.firstBackupAppVersion ?? appVersion.firstAppVersion,
                    memorySampler: memorySampler,
                    localFileBackupAttachmentCollector: localFileBackupAttachmentCollector,
                    tx: tx,
                )

                return try outputStreamMetadataProvider()
            }

            return outputStreamMetadata
        }
    }

    private func _exportBackup(
        outputStream stream: BackupArchiveOutputStream,
        localIdentifiers: LocalIdentifiers,
        purposeForLogging: String,
        startDate: Date,
        attachmentByteCounter: BackupArchiveAttachmentByteCounter,
        includedContentFilter: BackupArchive.IncludedContentFilter,
        currentAppVersion: String,
        firstAppVersion: String,
        memorySampler: MemorySampler,
        localFileBackupAttachmentCollector: LocalFileBackupAttachmentCollector?,
        tx: DBReadTransaction,
    ) throws {
        let bencher = BackupArchive.ArchiveBencher(
            dateProviderMonotonic: dateProviderMonotonic,
            memorySampler: memorySampler,
        )
        let perFrameAccumulator = BackupArchive.ArchivingContext.PerFrameAccumulator(
            attachmentByteCounter: attachmentByteCounter,
            localFileBackupAttachmentCollector: localFileBackupAttachmentCollector,
        )
        let remoteConfig = remoteConfigManager.currentConfig()
        let currentUploadEra = backupAttachmentUploadEraStore.currentUploadEra(tx: tx)
        let backupVersion = Constants.supportedBackupVersion

        // We already have a passed-in MRBK, but that came from outside this read tx so
        // refetch it to make sure. If it changed to a new value, use the new value, thats fine
        // (though unexpected). If it changed to _nil_ (should never happen on primaries), exit.
        guard let mediaRootBackupKey = localStorage.getMediaRootBackupKey(tx: tx) else {
            throw OWSAssertionError("MRBK unset as backup being created!")
        }

        var errors = [any BackupArchive.LoggableError]()
        let result = Result<Void, Error>(catching: {
            logger.info("Exporting for \(purposeForLogging) with version \(backupVersion), timestamp \(startDate.ows_millisecondsSince1970)")

            try autoreleasepool {
                try writeHeader(
                    stream: stream,
                    backupVersion: backupVersion,
                    startDate: startDate,
                    currentAppVersion: currentAppVersion,
                    firstAppVersion: firstAppVersion,
                    mediaRootBackupKey: mediaRootBackupKey,
                    tx: tx,
                )
            }
            try Task.checkCancellation()

            let customChatColorContext = BackupArchive.CustomChatColorArchivingContext(
                localIdentifiers: localIdentifiers,
                startDate: startDate,
                remoteConfig: remoteConfig,
                currentUploadEra: currentUploadEra,
                bencher: bencher,
                includedContentFilter: includedContentFilter,
                perFrameAccumulator: perFrameAccumulator,
                tx: tx,
            )
            try autoreleasepool {
                let accountDataResult = accountDataArchiver.archiveAccountData(
                    stream: stream,
                    context: customChatColorContext,
                )
                switch accountDataResult {
                case .success:
                    break
                case .failure(let error):
                    errors.append(error)
                    throw OWSAssertionError("Failed to archive account data")
                }
            }
            try Task.checkCancellation()

            let archivingContext = BackupArchive.ArchivingContext(
                localIdentifiers: localIdentifiers,
                startDate: startDate,
                remoteConfig: remoteConfig,
                currentUploadEra: currentUploadEra,
                bencher: bencher,
                includedContentFilter: includedContentFilter,
                perFrameAccumulator: perFrameAccumulator,
                tx: tx,
            )
            let localRecipientResult = localRecipientArchiver.archiveLocalRecipient(
                stream: stream,
                context: archivingContext,
            )

            try Task.checkCancellation()

            let localRecipientId: BackupArchive.RecipientId
            switch localRecipientResult {
            case .success(let success):
                localRecipientId = success
            case .failure(let error):
                errors.append(error)
                throw OWSAssertionError("Failed to archive local recipient!")
            }

            guard
                let localSignalRecipientRowId = localRecipientArchiver.fetchLocalRecipientRowId(
                    localIdentifiers: localIdentifiers,
                    tx: tx,
                )
            else {
                throw OWSAssertionError("Failed to fetch local recipient row ID!")
            }

            let recipientArchivingContext = BackupArchive.RecipientArchivingContext(
                localRecipientId: localRecipientId,
                localSignalRecipientRowId: localSignalRecipientRowId,
                localIdentifiers: localIdentifiers,
                startDate: startDate,
                remoteConfig: remoteConfig,
                currentUploadEra: currentUploadEra,
                bencher: bencher,
                includedContentFilter: includedContentFilter,
                perFrameAccumulator: perFrameAccumulator,
                tx: tx,
            )

            try autoreleasepool {
                switch releaseNotesRecipientArchiver.archiveReleaseNotesRecipient(
                    stream: stream,
                    context: recipientArchivingContext,
                ) {
                case .success:
                    break
                case .failure(let error):
                    errors.append(error)
                    throw OWSAssertionError("Failed to archive release notes channel!")
                }
            }
            try Task.checkCancellation()

            switch try contactRecipientArchiver.archiveAllContactRecipients(
                stream: stream,
                context: recipientArchivingContext,
            ) {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            switch try groupRecipientArchiver.archiveAllGroupRecipients(
                stream: stream,
                context: recipientArchivingContext,
            ) {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            switch try distributionListRecipientArchiver.archiveAllDistributionListRecipients(
                stream: stream,
                context: recipientArchivingContext,
            ) {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            switch try callLinkRecipientArchiver.archiveAllCallLinkRecipients(
                stream: stream,
                context: recipientArchivingContext,
            ) {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            let chatArchivingContext = BackupArchive.ChatArchivingContext(
                customChatColorContext: customChatColorContext,
                recipientContext: recipientArchivingContext,
                localIdentifiers: localIdentifiers,
                startDate: startDate,
                remoteConfig: remoteConfig,
                currentUploadEra: currentUploadEra,
                bencher: bencher,
                includedContentFilter: includedContentFilter,
                perFrameAccumulator: perFrameAccumulator,
                tx: tx,
            )
            let chatArchiveResult = try chatArchiver.archiveChats(
                stream: stream,
                context: chatArchivingContext,
            )
            switch chatArchiveResult {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            let installedStickerPackArchiveResult = try installedStickerPackArchiver.archiveStickerPacks(
                stream: stream,
                context: archivingContext,
            )
            switch installedStickerPackArchiveResult {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            let adHocCallArchiveResult = try adHocCallArchiver.archiveAdHocCalls(
                stream: stream,
                context: chatArchivingContext,
            )
            switch adHocCallArchiveResult {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            let chatItemArchiveResult = try chatItemArchiver.archiveInteractions(
                stream: stream,
                context: chatArchivingContext,
            )
            switch chatItemArchiveResult {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            let favoriteStickerArchiveResult = try favoriteStickerArchiver.archiveFavoriteStickers(
                stream: stream,
                context: archivingContext,
            )
            switch favoriteStickerArchiveResult {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            let chatFolderArchiveResult = try chatFolderArchiver.archiveChatFolders(
                stream: stream,
                context: recipientArchivingContext,
            )
            switch chatFolderArchiveResult {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            let hiddenStickerPackArchiveResult = try hiddenStickerPackArchiver.archiveStickerPacks(
                stream: stream,
                context: archivingContext,
            )
            switch hiddenStickerPackArchiveResult {
            case .success:
                break
            case .partialSuccess(let partialFailures):
                errors.append(contentsOf: partialFailures)
            case .completeFailure(let error):
                errors.append(error)
                throw BackupError()
            }

            try stream.closeFileStream()

            logger.info("Finished exporting backup")
            bencher.logResults()
        })
        processErrors(errors: errors, didFail: !result.isSuccess)
        return try result.get()
    }

    private func writeHeader(
        stream: BackupArchiveOutputStream,
        backupVersion: UInt64,
        startDate: Date,
        currentAppVersion: String,
        firstAppVersion: String,
        mediaRootBackupKey: MediaRootBackupKey,
        tx: DBReadTransaction,
    ) throws {
        var backupInfo = BackupProto_BackupInfo()
        backupInfo.version = backupVersion
        backupInfo.backupTimeMs = startDate.ows_millisecondsSince1970
        backupInfo.currentAppVersion = currentAppVersion
        backupInfo.firstAppVersion = firstAppVersion

        backupInfo.mediaRootBackupKey = mediaRootBackupKey.serialize()

        try stream.writeHeader(backupInfo)
    }

    // MARK: - Import

    public func backupRestoreState(tx: DBReadTransaction) -> BackupRestoreState {
        let raw = kvStore.fetchValue(
            Int64.self,
            forKey: Constants.keyValueStoreRestoreStateKey,
            tx: tx,
        ) ?? 0
        guard let value = BackupRestoreState(rawValue: raw) else {
            owsFailDebug("Unrecognized state!")
            return .none
        }
        return value
    }

    public func importEncryptedBackup(
        fileUrl: URL,
        localIdentifiers: LocalIdentifiers,
        isPrimaryDevice: Bool,
        source: BackupImportSource,
        progress progressSink: OWSProgressSink?,
        logger: PrefixedLogger,
    ) async throws {

        let backupEncryptionKey = try await source.deriveBackupEncryptionKeyWithSVRBIfNeeded(
            backupRequestManager: backupRequestManager,
            db: db,
            libsignalNet: libsignalNet,
            nonceStore: backupNonceMetadataStore,
            logger: logger,
        )

        try await _importBackup(
            fileUrl: fileUrl,
            localIdentifiers: localIdentifiers,
            isPrimaryDevice: isPrimaryDevice,
            progressSink: progressSink,
            benchTitle: "Import encrypted Backup",
            backupPurpose: source.libsignalPurpose,
            openInputStreamBlock: { fileUrl, frameRestoreProgress, tx in
                return try encryptedProtoStreamProvider.openEncryptedInputFileStream(
                    fileUrl: fileUrl,
                    source: source,
                    backupEncryptionKey: backupEncryptionKey,
                    frameRestoreProgress: frameRestoreProgress,
                    tx: tx,
                )
            },
        )
    }

#if TESTABLE_BUILD
    public func importPlaintextBackupForTests(
        fileUrl: URL,
        localIdentifiers: LocalIdentifiers,
    ) async throws {
        try await _importBackup(
            fileUrl: fileUrl,
            localIdentifiers: localIdentifiers,
            isPrimaryDevice: true,
            progressSink: nil,
            benchTitle: "Import plaintext Backup",
            backupPurpose: .remoteBackup,
            openInputStreamBlock: { fileUrl, frameRestoreProgress, _ in
                return try plaintextProtoStreamProvider.openPlaintextInputFileStream(
                    fileUrl: fileUrl,
                    frameRestoreProgress: frameRestoreProgress,
                )
            },
        )
    }
#endif

    /// Everything in this method MUST be idempotent, as partial progress can be made
    /// before app termination, which will result in this getting called again.
    public func finalizeBackupImport(progress: OWSProgressSink?) async {
        let oversizedTextProgress: OWSProgressSink?
        if let progress {
            oversizedTextProgress = progress.addChild(
                withLabel: "Import Backup: Process Oversized Text Attachments",
                unitCount: 5,
            )
        } else {
            oversizedTextProgress = nil
        }

        await oversizeTextArchiver.finishRestoringOversizedTextAttachments(
            progress: oversizedTextProgress,
        )

        await db.awaitableWrite { tx in
            kvStore.writeValue(
                BackupRestoreState.finalized.rawValue,
                forKey: Constants.keyValueStoreRestoreStateKey,
                tx: tx,
            )
        }
    }

    private func _importBackup(
        fileUrl: URL,
        localIdentifiers: LocalIdentifiers,
        isPrimaryDevice: Bool,
        progressSink: OWSProgressSink?,
        benchTitle: String,
        backupPurpose: MessageBackupPurpose,
        openInputStreamBlock: (
            URL,
            BackupArchiveImportFramesProgress?,
            DBReadTransaction,
        ) throws -> BackupArchiveProtoInputStream,
    ) async throws {
        let frameRestoreProgress: BackupArchiveImportFramesProgress?
        let recreateIndexesProgress: BackupArchiveImportRecreateIndexesProgress?
        let finalizeProgress: OWSProgressSink?
        if let progressSink {
            frameRestoreProgress = try .prepare(
                sink: progressSink.addChild(
                    withLabel: "Import Backup: Import Frames",
                    unitCount: 83,
                ),
                fileUrl: fileUrl,
            )
            recreateIndexesProgress = .prepare(
                sink: progressSink.addChild(
                    withLabel: "Import Backup: Recreate Indexes",
                    unitCount: 12,
                ),
            )
            finalizeProgress = progressSink.addChild(
                withLabel: "Import Backup: Finalize",
                unitCount: 5,
            )
        } else {
            frameRestoreProgress = nil
            recreateIndexesProgress = nil
            finalizeProgress = nil
        }

        let backupInfo = try await db.awaitableWriteWithRollbackIfThrows { tx in
            return try BenchMemory(
                title: benchTitle,
                memorySamplerRatio: Constants.memorySamplerFrameRatio,
                logInProduction: true,
            ) { memorySampler -> BackupProto_BackupInfo in
                return try self.databaseChangeObserver.disable(tx: tx) { tx in
                    let inputStream: BackupArchiveProtoInputStream
                    let inputFileSize: UInt64
                    do {
                        inputStream = try openInputStreamBlock(
                            fileUrl,
                            frameRestoreProgress,
                            tx,
                        )
                        inputFileSize = try OWSFileSystem.fileSize(of: fileUrl)
                    } catch {
                        logger.error("Failed to open input stream! \(error)")
                        throw error
                    }

                    return try self._importBackup(
                        inputStream: inputStream,
                        inputFileSize: inputFileSize,
                        localIdentifiers: localIdentifiers,
                        isPrimaryDevice: isPrimaryDevice,
                        backupPurpose: backupPurpose,
                        recreateIndexesProgress: recreateIndexesProgress,
                        memorySampler: memorySampler,
                        tx: tx,
                    )
                }
            }
        }

        appVersion.didRestoreFromBackup(
            backupCurrentAppVersion: backupInfo.currentAppVersion.nilIfEmpty,
            backupFirstAppVersion: backupInfo.firstAppVersion.nilIfEmpty,
        )

        await self.finalizeBackupImport(progress: finalizeProgress)
    }

    private func _importBackup(
        inputStream stream: BackupArchiveProtoInputStream,
        inputFileSize: UInt64,
        localIdentifiers: LocalIdentifiers,
        isPrimaryDevice: Bool,
        backupPurpose: MessageBackupPurpose,
        recreateIndexesProgress: BackupArchiveImportRecreateIndexesProgress?,
        memorySampler: MemorySampler,
        tx: DBWriteTransaction,
    ) throws -> BackupProto_BackupInfo {
        let bencher = BackupArchive.RestoreBencher(
            dateProviderMonotonic: dateProviderMonotonic,
            memorySampler: memorySampler,
        )

        switch backupRestoreState(tx: tx) {
        case .none:
            break
        case .unfinalized, .finalized:
            throw OWSAssertionError("Restoring from backup twice!")
        }

        let startDate = dateProvider()
        let remoteConfig = remoteConfigManager.currentConfig()
        let attachmentByteCounter = BackupArchiveAttachmentByteCounter()

        // Drops all indexes on the `TSInteraction` table before doing the
        // import, which dramatically speeds up the import. We'll then recreate
        // all these indexes in bulk afterwards.
        let interactionIndexes = try bencher.benchPreFrameRestoreAction(.DropInteractionIndexes) {
            try dropAllIndexes(
                forTable: InteractionRecord.databaseTableName,
                tx: tx,
            )
        }

        var frameErrors = [any BackupArchive.LoggableError]()
        let result = Result<BackupProto_BackupInfo, Error>(catching: {
            var hasMoreFrames = false
            var framesRestored: UInt64 = 0

            let backupInfo: BackupProto_BackupInfo
            switch stream.readHeader() {
            case .success(let header, let moreBytesAvailable):
                backupInfo = header
                hasMoreFrames = moreBytesAvailable
                framesRestored += 1
            case .emptyFinalFrame:
                throw OWSAssertionError("invalid empty header frame")
            case .protoDeserializationError(let error):
                // Fail if we fail to deserialize the header.
                frameErrors.append(BackupArchive.RestoreFrameError.restoreFrameError(
                    .invalidProtoData(.missingBackupInfoHeader),
                ))
                throw error
            }

            logger.info("Importing with version \(backupInfo.version), timestamp \(backupInfo.backupTimeMs)")

            guard backupInfo.version == Constants.supportedBackupVersion else {
                frameErrors.append(BackupArchive.RestoreFrameError.restoreFrameError(
                    .invalidProtoData(.unsupportedBackupInfoVersion),
                ))
                throw BackupImportError.unsupportedVersion
            }
            do {
                let mrbk = try BackupKey(contents: backupInfo.mediaRootBackupKey)
                localStorage.setMediaRootBackupKey(MediaRootBackupKey(backupKey: mrbk), tx: tx)
            } catch {
                frameErrors.append(BackupArchive.RestoreFrameError.restoreFrameError(
                    .invalidProtoData(.invalidMediaRootBackupKey),
                ))
                throw error
            }

            /// Wraps all the various "contexts" we pass to downstream archivers.
            struct Contexts {
                let accountData: BackupArchive.AccountDataRestoringContext
                let chat: BackupArchive.ChatRestoringContext
                let chatFolder: BackupArchiveChatFolderArchiver.RestoringContext
                var chatItem: BackupArchive.ChatItemRestoringContext
                let customChatColor: BackupArchive.CustomChatColorRestoringContext
                let hiddenStickerPack: BackupArchive.RestoringContext
                let installedStickerPack: BackupArchive.RestoringContext
                let recipient: BackupArchive.RecipientRestoringContext
                let stickerFavorites: BackupArchive.RestoringContext

                init(
                    localIdentifiers: LocalIdentifiers,
                    backupPurpose: MessageBackupPurpose,
                    startDate: Date,
                    remoteConfig: RemoteConfig,
                    attachmentByteCounter: BackupArchiveAttachmentByteCounter,
                    isPrimaryDevice: Bool,
                    tx: DBWriteTransaction,
                ) {
                    accountData = BackupArchive.AccountDataRestoringContext(
                        backupPurpose: backupPurpose,
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                    customChatColor = BackupArchive.CustomChatColorRestoringContext(
                        accountDataContext: accountData,
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                    recipient = BackupArchive.RecipientRestoringContext(
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                    chatFolder = BackupArchiveChatFolderArchiver.RestoringContext(recipientContext: recipient)
                    chat = BackupArchive.ChatRestoringContext(
                        customChatColorContext: customChatColor,
                        recipientContext: recipient,
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                    chatItem = BackupArchive.ChatItemRestoringContext(
                        accountDataContext: accountData,
                        chatContext: chat,
                        recipientContext: recipient,
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                    hiddenStickerPack = BackupArchive.RestoringContext(
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                    installedStickerPack = BackupArchive.RestoringContext(
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                    stickerFavorites = BackupArchive.RestoringContext(
                        localIdentifiers: localIdentifiers,
                        startDate: startDate,
                        remoteConfig: remoteConfig,
                        attachmentByteCounter: attachmentByteCounter,
                        isPrimaryDevice: isPrimaryDevice,
                        tx: tx,
                    )
                }
            }
            let contexts = Contexts(
                localIdentifiers: localIdentifiers,
                backupPurpose: backupPurpose,
                startDate: startDate,
                remoteConfig: remoteConfig,
                attachmentByteCounter: attachmentByteCounter,
                isPrimaryDevice: isPrimaryDevice,
                tx: tx,
            )

            while hasMoreFrames {
                try Task.checkCancellation()
                try autoreleasepool {
                    let frame: BackupProto_Frame?
                    switch stream.readFrame() {
                    case let .success(_frame, moreBytesAvailable):
                        frame = _frame
                        hasMoreFrames = moreBytesAvailable
                        framesRestored += 1
                    case .emptyFinalFrame:
                        frame = nil
                        hasMoreFrames = false
                    case .protoDeserializationError(let error):
                        throw OWSAssertionError("Failed to deserialize proto frame! \(error)")
                    }

                    guard
                        let frame,
                        let frameItem = frame.item
                    else {
                        if hasMoreFrames {
                            frameErrors.append(BackupArchive.UnrecognizedEnumError(
                                enumType: BackupProto_Frame.OneOf_Item.self,
                            ))
                        }
                        return
                    }

                    try bencher.processFrame { frameBencher in
                        defer {
                            frameBencher.didProcessFrame(frame)
                        }

                        switch frameItem {
                        case .recipient(let recipient):
                            let recipientResult: BackupArchive.RestoreFrameResult
                            switch recipient.destination {
                            case nil:
                                recipientResult = .unrecognizedEnum(BackupArchive.UnrecognizedEnumError(
                                    enumType: BackupProto_Recipient.OneOf_Destination.self,
                                ))
                            case .self_p(let selfRecipientProto):
                                recipientResult = localRecipientArchiver.restoreSelfRecipient(
                                    selfRecipientProto,
                                    recipient: recipient,
                                    context: contexts.recipient,
                                )
                            case .contact(let contactRecipientProto):
                                recipientResult = contactRecipientArchiver.restoreContactRecipientProto(
                                    contactRecipientProto,
                                    recipient: recipient,
                                    context: contexts.recipient,
                                )
                            case .group(let groupRecipientProto):
                                recipientResult = groupRecipientArchiver.restoreGroupRecipientProto(
                                    groupRecipientProto,
                                    recipient: recipient,
                                    context: contexts.recipient,
                                )
                            case .distributionList(let distributionListRecipientProto):
                                recipientResult = distributionListRecipientArchiver.restoreDistributionListRecipientProto(
                                    distributionListRecipientProto,
                                    recipient: recipient,
                                    context: contexts.recipient,
                                )
                            case .releaseNotes(let releaseNotesRecipientProto):
                                recipientResult = releaseNotesRecipientArchiver.restoreReleaseNotesRecipientProto(
                                    releaseNotesRecipientProto,
                                    recipient: recipient,
                                    context: contexts.recipient,
                                )
                            case .callLink(let callLinkRecipientProto):
                                recipientResult = callLinkRecipientArchiver.restoreCallLinkRecipientProto(
                                    callLinkRecipientProto,
                                    recipient: recipient,
                                    context: contexts.recipient,
                                )
                            }

                            switch recipientResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        case .chat(let chat):
                            let chatResult = chatArchiver.restore(
                                chat,
                                context: contexts.chat,
                            )
                            switch chatResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        case .chatItem(let chatItem):
                            let chatItemResult = chatItemArchiver.restore(
                                chatItem,
                                context: contexts.chatItem,
                            )
                            switch chatItemResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        case .account(let backupProtoAccountData):
                            let accountDataResult = accountDataArchiver.restore(
                                backupProtoAccountData,
                                context: contexts.accountData,
                                chatColorsContext: contexts.customChatColor,
                                chatItemContext: contexts.chatItem,
                            )
                            switch accountDataResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                                // We always fail if we fail to import account data, even in prod.
                                throw BackupError()
                            }
                        case .installedStickerPack(let backupProtoStickerPack):
                            let stickerPackResult = installedStickerPackArchiver.restore(
                                backupProtoStickerPack,
                                context: contexts.installedStickerPack,
                            )
                            switch stickerPackResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        case .adHocCall(let backupProtoAdHocCall):
                            let adHocCallResult = adHocCallArchiver.restore(
                                backupProtoAdHocCall,
                                context: contexts.chatItem,
                            )
                            switch adHocCallResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        case .notificationProfile:
                            // Notification profiles are unsupported on iOS and
                            // we do not even round trip them per spec.
                            break
                        case .chatFolder(let proto):
                            switch chatFolderArchiver.restore(proto, context: contexts.chatFolder) {
                            case .success:
                                break
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                            case .partialRestore(let errors), .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        case .hiddenStickerPack(let backupProtoStickerPack):
                            let stickerPackResult = hiddenStickerPackArchiver.restore(
                                backupProtoStickerPack,
                                context: contexts.hiddenStickerPack,
                            )
                            switch stickerPackResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        case .favoriteStickerList(let backupProtoFavoriteStickerList):
                            let favoriteStickerResult = favoriteStickerArchiver.restore(
                                backupProtoFavoriteStickerList,
                                context: contexts.stickerFavorites,
                            )
                            switch favoriteStickerResult {
                            case .success:
                                return
                            case .unrecognizedEnum(let error):
                                frameErrors.append(error)
                                return
                            case .partialRestore(let errors):
                                frameErrors.append(contentsOf: errors)
                            case .failure(let errors):
                                frameErrors.append(contentsOf: errors)
                            }
                        }
                    }
                }
            }

            stream.closeFileStream()

            // Now that we've imported successfully, we want to recreate the
            // the indexes we temporarily dropped.
            recreateIndexesProgress?.willStartIndexRecreation(totalFramesRestored: framesRestored)
            try bencher.benchPostFrameRestoreAction(.RecreateInteractionIndexes) {
                try createIndexes(
                    interactionIndexes,
                    onTable: InteractionRecord.databaseTableName,
                    tx: tx,
                )
            }
            recreateIndexesProgress?.didFinishIndexRecreation()

            // Take any necessary post-frame-restore actions.
            try postFrameRestoreActionManager.performPostFrameRestoreActions(
                recipientActions: contexts.recipient.postFrameRestoreActions,
                chatActions: contexts.chat.postFrameRestoreActions,
                bencher: bencher,
                chatItemContext: contexts.chatItem,
            )

            // Index threads synchronously, since that should be fast.
            bencher.benchPostFrameRestoreAction(.IndexThreads) {
                fullTextSearchIndexer.indexThreads(tx: tx)
            }

            // Schedule background message indexing, since that'll be slow.
            try fullTextSearchIndexer.scheduleMessagesJob(tx: tx)

            // Record that we've restored a Backup!
            kvStore.writeValue(
                BackupRestoreState.unfinalized.rawValue,
                forKey: Constants.keyValueStoreRestoreStateKey,
                tx: tx,
            )

            // Populate "last Backup" details, since otherwise they'll be blank
            // and imply the user has no Backup.
            backupSettingsStore.setLastBackupDetails(
                date: Date(millisecondsSince1970: backupInfo.backupTimeMs),
                backupFileSizeBytes: inputFileSize,
                backupMediaSizeBytes: attachmentByteCounter.remoteAttachmentByteSize(),
                tx: tx,
            )

            tx.addSyncCompletion { [self] in
                Task {
                    do {
                        // Kick off avatar fetches enqueued during restore.
                        try await avatarFetcher.runIfNeeded()
                    } catch {
                        logger.error("Failed to fetch avatars: \(error)")
                    }
                }

                Task {
                    do {
                        try await localFileBackupManager.restoreLocalFileBackupAttachments()
                    } catch {
                        logger.error("Error restoring attachments from local file backup: \(error)")
                    }

                    do {
                        // Kick off attachment downloads enqueued during restore.
                        try await backupAttachmentCoordinator.restoreAttachmentsIfNeeded()
                    } catch {
                        logger.error("Unable to restore remote backup attachments: \(error)")
                    }
                }

                // We may have inserted disappearing messages, so we need to let
                // the expiration job know.
                disappearingMessagesExpirationJob.restart()
            }

            logger.info("Imported with version \(backupInfo.version), timestamp \(backupInfo.backupTimeMs)")
            logger.info("Backup app version: \(backupInfo.currentAppVersion.nilIfEmpty ?? "Missing!")")
            logger.info("Backup first app version: \(backupInfo.firstAppVersion.nilIfEmpty ?? "Missing!")")
            bencher.logResults()

            return backupInfo
        })

        processErrors(errors: frameErrors, didFail: !result.isSuccess)
        return try result.get()
    }

    // MARK: -

    private struct SQLiteIndexInfo {
        let tableName: String
        let sqlThatCreatedIndex: String
    }

    private func dropAllIndexes(
        forTable tableName: String,
        tx: DBWriteTransaction,
    ) throws -> [SQLiteIndexInfo] {
        let allIndexesOnTable: [GRDB.IndexInfo] = try tx.database.indexes(on: tableName)

        var sqliteIndexInfos = [SQLiteIndexInfo]()

        for index in allIndexesOnTable {
            if index.name.contains("autoindex") {
                // Skip indexes automatically created by SQLite, such as on
                // primary keys.
                continue
            }

            guard
                let sqlThatCreatedIndex = try String.fetchOne(
                    tx.database,
                    sql: """
                        SELECT sql FROM sqlite_master
                        WHERE type = 'index'
                        AND name = '\(index.name)'
                    """,
                )
            else {
                throw OWSAssertionError("Failed to get SQL for creating index \(index.name)!")
            }

            sqliteIndexInfos.append(SQLiteIndexInfo(
                tableName: tableName,
                sqlThatCreatedIndex: sqlThatCreatedIndex,
            ))

            try tx.database.drop(index: index.name)
        }

        return sqliteIndexInfos
    }

    private func createIndexes(
        _ indexInfos: [SQLiteIndexInfo],
        onTable tableName: String,
        tx: DBWriteTransaction,
    ) throws {
        owsPrecondition(indexInfos.allSatisfy { $0.tableName == tableName })

        for indexInfo in indexInfos {
            try tx.database.execute(sql: indexInfo.sqlThatCreatedIndex)
        }
    }

    // MARK: -

    private func processErrors(
        errors: [any BackupArchive.LoggableError],
        didFail: Bool,
    ) {
        let collapsedErrors = BackupArchive.collapse(errors)
        guard let firstError = collapsedErrors.first else {
            return
        }

        var maxLogLevel = firstError.logLevel
        for collapsedError in collapsedErrors {
            collapsedError.log()
            maxLogLevel = max(maxLogLevel, collapsedError.logLevel)
        }

        if maxLogLevel > BackupArchive.LogLevel.warning {
            // Do an async write, since in the case of an error we may roll back
            // the transaction we're in.
            Task {
                await db.awaitableWrite { tx in
                    backupArchiveErrorStore.setHasError(true, tx: tx)
                }
            }
        }
    }

    private func validateEncryptedBackup(
        fileUrl: URL,
        backupEncryptionKey: MessageBackupKey,
        backupPurpose: MessageBackupPurpose,
    ) async throws {
        let fileSize = try OWSFileSystem.fileSize(ofPath: fileUrl.path)

        do {
            let result = try validateMessageBackup(
                key: backupEncryptionKey,
                purpose: backupPurpose,
                length: fileSize,
                makeStream: { () throws -> SignalInputStream in
                    return try FileHandle(forReadingFrom: fileUrl)
                },
            )
            if result.fields.count > 0 {
                logger.warn("Unknown fields during Backup validation! \(result.fields)")
            }
        } catch let validationError as MessageBackupValidationError {
            await db.awaitableWrite { tx in
                backupArchiveErrorStore.setHasError(true, tx: tx)
            }

            throw OWSAssertionError("Backup validation failed! \(validationError.errorMessage); unknown fields \(validationError.unknownFields.fields)")
        } catch {
            throw OWSAssertionError("Backup validation failed! \(error)")
        }
    }

    // MARK: -

    public func scheduleRestoreFromSVRBBeforeNextExport(tx: DBWriteTransaction) {
        kvStore.writeValue(
            true,
            forKey: Constants.keyValueStoreNeedForwardSecrecyTokenFetchKey,
            tx: tx,
        )
    }

    private func needsRestoreFromSVRBBeforeRemoteExport(tx: DBReadTransaction) -> Bool {
        return kvStore.fetchValue(
            Bool.self,
            forKey: Constants.keyValueStoreNeedForwardSecrecyTokenFetchKey,
            tx: tx,
        ) ?? false
    }

    private func fetchRemoteSVRBForwardSecrecyToken(
        key: MessageRootBackupKey,
        auth: ChatServiceAuth,
        logger: PrefixedLogger,
    ) async throws {
        let backupServiceAuth = try await backupRequestManager.fetchBackupServiceAuthForRegistration(
            key: key,
            localAci: key.aci,
            chatServiceAuth: auth,
            logger: logger,
        )

        let metadataHeader: BackupNonce.MetadataHeader
        do {
            metadataHeader = try await backupCdnInfo(
                backupAuth: backupServiceAuth,
                logger: logger,
            ).metadataHeader
        } catch let error as OWSHTTPError where error.responseStatusCode == 404 {
            // If no backup is found, treat this as unrecoverable
            throw SVRBError.unrecoverable
        }

        let nonceSource = BackupImportSource.NonceMetadataSource.svrB(header: metadataHeader, auth: auth)
        let source = BackupImportSource.remote(key: key, nonceSource: nonceSource)
        _ = try await source.deriveBackupEncryptionKeyWithSVRBIfNeeded(
            backupRequestManager: backupRequestManager,
            db: db,
            libsignalNet: libsignalNet,
            nonceStore: backupNonceMetadataStore,
            logger: logger,
        )
    }
}
