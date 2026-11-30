//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

/// Temporary bridge between [legacy code that uses global accessors for manager instances]
/// and [new code that expects references to instances to be explicitly passed around].
///
/// Ideally, all references to dependencies (singletons or otherwise) are passed to a class
/// in its initializer. Most existing code is not written that way, and expects to pull dependencies
/// from global static state (e.g. `SSKEnvironment` and `Dependencies`)
///
/// This lets you put off piping through references many layers deep to the usage site,
/// and access global state but with a few advantages over legacy methods:
/// 1) Not a protocol + extension; you must explicitly access members via the shared instance
/// 2) Swift-only, no need for @objc
/// 3) Classes within this container should themselves adhere to modern design principles: NOT accessing
///   global state or `Dependencies`, being protocolized, taking all dependencies
///   explicitly on initialization, and encapsulated for easy testing.
///
/// It is preferred **NOT** to use this class, and to take dependencies on init instead, but it is
/// better to use this class than to use `Dependencies`.
public class DependenciesBridge {

    /// Only available after calling `setupSingleton(...)`.
    public static var shared: DependenciesBridge {
        guard let _shared else {
            owsFail("DependenciesBridge has not yet been set up!")
        }

        return _shared
    }

    private static var _shared: DependenciesBridge?

#if TESTABLE_BUILD
    static var hasShared: Bool {
        return _shared != nil
    }
#endif

    static func setShared(_ dependenciesBridge: DependenciesBridge?, isRunningTests: Bool) {
        owsPrecondition((_shared == nil && dependenciesBridge != nil) || isRunningTests)
        Self._shared = dependenciesBridge
    }

    public let accountAttributesUpdater: AccountAttributesUpdater
    public let accountEntropyPoolManager: AccountEntropyPoolManager
    public let aciContactShareNameManager: any AciContactShareNameManager
    public let adHocCallRecordManager: any AdHocCallRecordManager
    public let adminDeleteManager: AdminDeleteManager
    public let appExpiry: AppExpiry
    public let attachmentContentValidator: AttachmentContentValidator
    public let attachmentDownloadManager: AttachmentDownloadManager
    public let attachmentDownloadStore: AttachmentDownloadStore
    public let attachmentManager: AttachmentManager
    public let attachmentStore: AttachmentStore
    public let attachmentThumbnailService: AttachmentThumbnailService
    public let attachmentBackfillManager: AttachmentBackfillManager
    public let attachmentUploadManager: AttachmentUploadManager
    public let attachmentValidationBackfillMigrator: AttachmentValidationBackfillMigrator
    public let attachmentViewOnceManager: AttachmentViewOnceManager
    public let audioWaveformManager: AudioWaveformManager
    public let authorMergeHelper: AuthorMergeHelper
    public let avatarDefaultColorManager: AvatarDefaultColorManager
    public let backgroundMessageFetcherFactory: BackgroundMessageFetcherFactory
    public let backupArchiveManager: BackupArchiveManager
    public let backupAttachmentDownloadProgress: BackupAttachmentDownloadProgress
    public let backupAttachmentDownloadStore: BackupAttachmentDownloadStore
    public let backupAttachmentDownloadQueueStatusManager: BackupAttachmentDownloadQueueStatusManager
    public let backupAttachmentCoordinator: BackupAttachmentCoordinator
    public let backupAttachmentUploadProgress: BackupAttachmentUploadProgress
    public let backupAttachmentUploadQueueStatusManager: BackupAttachmentUploadQueueStatusManager
    public let backupAttachmentUploadStore: BackupAttachmentUploadStore
    public let backupExportJobRunner: BackupExportJobRunner
    public let backupFailureStateManager: BackupFailureStateManager
    public let backupIdService: BackupIdService
    public let backupKeyService: BackupKeyService
    public let backupListMediaManager: BackupListMediaManager
    public let backupListMediaStore: BackupListMediaStore
    public let backupPlanManager: BackupPlanManager
    public let backupRequestManager: BackupRequestManager
    public let backupSubscriptionManager: BackupSubscriptionManager
    public let backupTestFlightEntitlementManager: BackupTestFlightEntitlementManager
    public let badgeCountFetcher: BadgeCountFetcher
    public let callLinkStore: CallLinkRecordStore
    public let callRecordDeleteManager: any CallRecordDeleteManager
    public let callRecordMissedCallManager: CallRecordMissedCallManager
    public let callRecordQuerier: CallRecordQuerier
    public let callRecordStore: CallRecordStore
    public let changePhoneNumberPniManager: ChangePhoneNumberPniManager
    public let chatColorSettingStore: ChatColorSettingStore
    public let chatConnectionManager: ChatConnectionManager
    public let chatFolderManager: ChatFolderManager
    public let chatFolderStore: ChatFolderStore
    public let clockSkewManager: ClockSkewManager
    public let contactShareManager: ContactShareManager
    public let cron: Cron
    public let currentCallProvider: any CurrentCallProvider
    public let databaseChangeObserver: DatabaseChangeObserver
    public let db: any DB
    public let decryptionPlaceholderExpirationJob: OWSDecryptionPlaceholderExpirationJob
    public let deletedCallRecordExpirationJob: DeletedCallRecordExpirationJob
    let deletedCallRecordStore: DeletedCallRecordStore
    let deleteForMeIncomingSyncMessageManager: DeleteForMeIncomingSyncMessageManager
    public let deleteForMeOutgoingSyncMessageManager: DeleteForMeOutgoingSyncMessageManager
    public let deviceManager: OWSDeviceManager
    public let deviceService: OWSDeviceService
    public let deviceStore: OWSDeviceStore
    public let deviceSleepManager: (any DeviceSleepManager)?
    public let disappearingMessagesConfigurationStore: DisappearingMessagesConfigurationStore
    public let disappearingMessagesExpirationJob: DisappearingMessagesExpirationJob
    public let donationPermitFetcher: DonationPermitFetcher
    public let donationReceiptCredentialResultStore: DonationReceiptCredentialResultStore
    public let donationSubscriptionManager: DonationSubscriptionManager
    public let editManager: EditManager
    public let editMessageStore: EditMessageStore
    public let favoriteStickerExpirationJob: FavoriteStickerExpirationJob
    public let groupCallRecordManager: GroupCallRecordManager
    public let groupDataDeletionManager: any GroupDataDeletionManager
    public let groupMemberUpdater: GroupMemberUpdater
    public let groupSendEndorsementStore: GroupSendEndorsementStore
    public let groupUpdateInfoMessageInserter: GroupUpdateInfoMessageInserter
    public let hiddenStickerPackExpirationJob: HiddenStickerPackExpirationJob
    public let identityKeyMismatchManager: IdentityKeyMismatchManager
    public let identityManager: OWSIdentityManager
    public let inactiveLinkedDeviceFinder: InactiveLinkedDeviceFinder
    public let inactivePrimaryDeviceStore: InactivePrimaryDeviceStore
    let incomingCallEventSyncMessageManager: IncomingCallEventSyncMessageManager
    let incomingCallLogEventSyncMessageManager: IncomingCallLogEventSyncMessageManager
    public let incomingPniChangeNumberProcessor: IncomingPniChangeNumberProcessor
    public let individualCallRecordManager: IndividualCallRecordManager
    public let installedStickerPackExpirationJob: InstalledStickerPackExpirationJob
    public let interactionDeleteManager: InteractionDeleteManager
    public let interactionStore: InteractionStore
    public let keyTransparencyManager: KeyTransparencyManager
    public let lastVisibleInteractionStore: LastVisibleInteractionStore
    public let libsignalNet: LibSignalClient.Net
    public let linkAndSyncManager: LinkAndSyncManager
    public let linkPreviewManager: LinkPreviewManager
    public let linkPreviewSettingStore: LinkPreviewSettingStore
    public let linkPreviewSettingManager: any LinkPreviewSettingManager
    public let accountKeyStore: AccountKeyStore
    let localProfileChecker: LocalProfileChecker
    public let localFileBackupAttachmentRestoreProgress: LocalFileBackupAttachmentRestoreProgress
    public let localFileBackupExportJobRunner: LocalFileBackupExportJobRunner
    public let localFileBackupManager: LocalFileBackupManager
    public let localUsernameManager: LocalUsernameManager
    public let mediaBandwidthPreferenceStore: MediaBandwidthPreferenceStore
    public let messageSender: any MessageSender
    public let messageStickerManager: MessageStickerManager
    public let nicknameManager: any NicknameManager
    public let notificationPreferencesManager: NotificationPreferencesManager
    public let orphanedAttachmentCleaner: OrphanedAttachmentCleaner
    public let archivedPaymentStore: ArchivedPaymentStore
    public let pendingIDEALDonationStore: PendingIDEALDonationStore
    public let phoneNumberDiscoverabilityManager: PhoneNumberDiscoverabilityManager
    public let phoneNumberVisibilityFetcher: any PhoneNumberVisibilityFetcher
    public let pinnedMessageManager: PinnedMessageManager
    public let pinnedMessageExpirationJob: PinnedMessageExpirationJob
    public let pinnedThreadManager: PinnedThreadManager
    let pinnedThreadStore: PinnedThreadStore
    public let plaintextTakeoutManager: PlaintextTakeoutManager
    public let pollMessageManager: PollMessageManager
    public let preKeyManager: PreKeyManager
    public let privateStoryThreadDeletionManager: any PrivateStoryThreadDeletionManager
    public let profileBadgeManager: ProfileBadgeManager
    public let quotedReplyManager: QuotedReplyManager
    public let recipientCapabilityStore: RecipientCapabilityStore
    public let recipientFetcher: RecipientFetcher
    public let recipientHidingManager: RecipientHidingManager
    public let recipientIdFinder: RecipientIdFinder
    public let recipientManager: any SignalRecipientManager
    public let recipientMerger: RecipientMerger
    public let registrationSessionManager: RegistrationSessionManager
    public let registrationStateChangeManager: RegistrationStateChangeManager
    public let remoteReleaseNotesService: any RemoteReleaseNotesServiceProtocol
    public let searchableNameIndexer: SearchableNameIndexer
    let senderKeySendingManager: SenderKeySendingManager
    public let sentMessageTranscriptReceiver: SentMessageTranscriptReceiver
    public let signalProtocolStoreManager: SignalProtocolStoreManager
    public let svr: SecureValueRecovery
    public let svrAuthCredentialManager: SVRAuthCredentialManager
    public let senderKeyStore: SenderKeyStore
    public let stickerDownloader: any StickerDownloader
    public let stickerManager: StickerManager
    public let storageServiceRecordIkmMigrator: StorageServiceRecordIkmMigrator
    public let storyMessageExpirationJob: StoryMessageExpirationJob
    public let storyRecipientManager: StoryRecipientManager
    public let storyRecipientStore: StoryRecipientStore
    public let subscriptionConfigManager: SubscriptionConfigManager
    public let svrLocalStorage: SVRLocalStorage
    public let threadReplyInfoStore: ThreadReplyInfoStore
    public let threadDeletionManager: ThreadDeletionManager
    public let threadMuteManager: ThreadMuteManager
    public let threadStore: ThreadStore
    public let tsAccountManager: TSAccountManager
    public let unreadReminderManager: UnreadReminderManager
    public let usernameEducationManager: UsernameEducationManager
    public let usernameLookupManager: UsernameLookupManager
    public let usernameValidationManager: UsernameValidationManager
    public let wallpaperImageStore: WallpaperImageStore
    public let wallpaperStore: WallpaperStore

    init(
        accountAttributesUpdater: AccountAttributesUpdater,
        accountEntropyPoolManager: AccountEntropyPoolManager,
        aciContactShareNameManager: any AciContactShareNameManager,
        adHocCallRecordManager: any AdHocCallRecordManager,
        adminDeleteManager: AdminDeleteManager,
        appExpiry: AppExpiry,
        attachmentContentValidator: AttachmentContentValidator,
        attachmentDownloadManager: AttachmentDownloadManager,
        attachmentDownloadStore: AttachmentDownloadStore,
        attachmentManager: AttachmentManager,
        attachmentStore: AttachmentStore,
        attachmentThumbnailService: AttachmentThumbnailService,
        attachmentBackfillManager: AttachmentBackfillManager,
        attachmentUploadManager: AttachmentUploadManager,
        attachmentValidationBackfillMigrator: AttachmentValidationBackfillMigrator,
        attachmentViewOnceManager: AttachmentViewOnceManager,
        audioWaveformManager: AudioWaveformManager,
        authorMergeHelper: AuthorMergeHelper,
        avatarDefaultColorManager: AvatarDefaultColorManager,
        backgroundMessageFetcherFactory: BackgroundMessageFetcherFactory,
        backupArchiveManager: BackupArchiveManager,
        backupAttachmentDownloadProgress: BackupAttachmentDownloadProgress,
        backupAttachmentDownloadStore: BackupAttachmentDownloadStore,
        backupAttachmentDownloadQueueStatusManager: BackupAttachmentDownloadQueueStatusManager,
        backupAttachmentCoordinator: BackupAttachmentCoordinator,
        backupAttachmentUploadProgress: BackupAttachmentUploadProgress,
        backupAttachmentUploadQueueStatusManager: BackupAttachmentUploadQueueStatusManager,
        backupAttachmentUploadStore: BackupAttachmentUploadStore,
        backupExportJobRunner: BackupExportJobRunner,
        backupFailureStateManager: BackupFailureStateManager,
        backupIdService: BackupIdService,
        backupKeyService: BackupKeyService,
        backupListMediaManager: BackupListMediaManager,
        backupListMediaStore: BackupListMediaStore,
        backupRequestManager: BackupRequestManager,
        backupPlanManager: BackupPlanManager,
        backupSubscriptionManager: BackupSubscriptionManager,
        backupTestFlightEntitlementManager: BackupTestFlightEntitlementManager,
        badgeCountFetcher: BadgeCountFetcher,
        callLinkStore: CallLinkRecordStore,
        callRecordDeleteManager: CallRecordDeleteManager,
        callRecordMissedCallManager: CallRecordMissedCallManager,
        callRecordQuerier: CallRecordQuerier,
        callRecordStore: CallRecordStore,
        changePhoneNumberPniManager: ChangePhoneNumberPniManager,
        chatColorSettingStore: ChatColorSettingStore,
        chatConnectionManager: ChatConnectionManager,
        chatFolderManager: ChatFolderManager,
        chatFolderStore: ChatFolderStore,
        clockSkewManager: ClockSkewManager,
        contactShareManager: ContactShareManager,
        cron: Cron,
        currentCallProvider: any CurrentCallProvider,
        databaseChangeObserver: DatabaseChangeObserver,
        db: any DB,
        decryptionPlaceholderExpirationJob: OWSDecryptionPlaceholderExpirationJob,
        deletedCallRecordExpirationJob: DeletedCallRecordExpirationJob,
        deletedCallRecordStore: DeletedCallRecordStore,
        deleteForMeIncomingSyncMessageManager: DeleteForMeIncomingSyncMessageManager,
        deleteForMeOutgoingSyncMessageManager: DeleteForMeOutgoingSyncMessageManager,
        deviceManager: OWSDeviceManager,
        deviceService: OWSDeviceService,
        deviceSleepManager: (any DeviceSleepManager)?,
        deviceStore: OWSDeviceStore,
        disappearingMessagesConfigurationStore: DisappearingMessagesConfigurationStore,
        disappearingMessagesExpirationJob: DisappearingMessagesExpirationJob,
        donationPermitFetcher: DonationPermitFetcher,
        donationReceiptCredentialResultStore: DonationReceiptCredentialResultStore,
        donationSubscriptionManager: DonationSubscriptionManager,
        editManager: EditManager,
        editMessageStore: EditMessageStore,
        favoriteStickerExpirationJob: FavoriteStickerExpirationJob,
        groupCallRecordManager: GroupCallRecordManager,
        groupDataDeletionManager: any GroupDataDeletionManager,
        groupMemberUpdater: GroupMemberUpdater,
        groupSendEndorsementStore: GroupSendEndorsementStore,
        groupUpdateInfoMessageInserter: GroupUpdateInfoMessageInserter,
        hiddenStickerPackExpirationJob: HiddenStickerPackExpirationJob,
        identityKeyMismatchManager: IdentityKeyMismatchManager,
        identityManager: OWSIdentityManager,
        inactiveLinkedDeviceFinder: InactiveLinkedDeviceFinder,
        inactivePrimaryDeviceStore: InactivePrimaryDeviceStore,
        incomingCallEventSyncMessageManager: IncomingCallEventSyncMessageManager,
        incomingCallLogEventSyncMessageManager: IncomingCallLogEventSyncMessageManager,
        incomingPniChangeNumberProcessor: IncomingPniChangeNumberProcessor,
        individualCallRecordManager: IndividualCallRecordManager,
        installedStickerPackExpirationJob: InstalledStickerPackExpirationJob,
        interactionDeleteManager: InteractionDeleteManager,
        interactionStore: InteractionStore,
        keyTransparencyManager: KeyTransparencyManager,
        lastVisibleInteractionStore: LastVisibleInteractionStore,
        libsignalNet: LibSignalClient.Net,
        linkAndSyncManager: LinkAndSyncManager,
        linkPreviewManager: LinkPreviewManager,
        linkPreviewSettingStore: LinkPreviewSettingStore,
        linkPreviewSettingManager: any LinkPreviewSettingManager,
        localFileBackupAttachmentRestoreProgress: LocalFileBackupAttachmentRestoreProgress,
        localFileBackupExportJobRunner: LocalFileBackupExportJobRunner,
        accountKeyStore: AccountKeyStore,
        localFileBackupManager: LocalFileBackupManager,
        localProfileChecker: LocalProfileChecker,
        localUsernameManager: LocalUsernameManager,
        mediaBandwidthPreferenceStore: MediaBandwidthPreferenceStore,
        messageSender: any MessageSender,
        messageStickerManager: MessageStickerManager,
        nicknameManager: any NicknameManager,
        notificationPreferencesManager: NotificationPreferencesManager,
        orphanedAttachmentCleaner: OrphanedAttachmentCleaner,
        archivedPaymentStore: ArchivedPaymentStore,
        pendingIDEALDonationStore: PendingIDEALDonationStore,
        phoneNumberDiscoverabilityManager: PhoneNumberDiscoverabilityManager,
        phoneNumberVisibilityFetcher: any PhoneNumberVisibilityFetcher,
        pinnedMessageManager: PinnedMessageManager,
        pinnedMessageExpirationJob: PinnedMessageExpirationJob,
        pinnedThreadManager: any PinnedThreadManager,
        pinnedThreadStore: PinnedThreadStore,
        plaintextTakeoutManager: PlaintextTakeoutManager,
        pollMessageManager: PollMessageManager,
        preKeyManager: PreKeyManager,
        privateStoryThreadDeletionManager: any PrivateStoryThreadDeletionManager,
        profileBadgeManager: ProfileBadgeManager,
        quotedReplyManager: QuotedReplyManager,
        recipientCapabilityStore: RecipientCapabilityStore,
        recipientFetcher: RecipientFetcher,
        recipientHidingManager: RecipientHidingManager,
        recipientIdFinder: RecipientIdFinder,
        recipientManager: any SignalRecipientManager,
        recipientMerger: RecipientMerger,
        registrationSessionManager: RegistrationSessionManager,
        registrationStateChangeManager: RegistrationStateChangeManager,
        remoteReleaseNotesService: any RemoteReleaseNotesServiceProtocol,
        searchableNameIndexer: SearchableNameIndexer,
        senderKeySendingManager: SenderKeySendingManager,
        senderKeyStore: SenderKeyStore,
        sentMessageTranscriptReceiver: SentMessageTranscriptReceiver,
        signalProtocolStoreManager: SignalProtocolStoreManager,
        stickerDownloader: any StickerDownloader,
        stickerManager: StickerManager,
        storageServiceRecordIkmMigrator: StorageServiceRecordIkmMigrator,
        storyMessageExpirationJob: StoryMessageExpirationJob,
        storyRecipientManager: StoryRecipientManager,
        storyRecipientStore: StoryRecipientStore,
        subscriptionConfigManager: SubscriptionConfigManager,
        svr: SecureValueRecovery,
        svrAuthCredentialManager: SVRAuthCredentialManager,
        svrLocalStorage: SVRLocalStorage,
        threadReplyInfoStore: ThreadReplyInfoStore,
        threadDeletionManager: ThreadDeletionManager,
        threadMuteManager: ThreadMuteManager,
        threadStore: ThreadStore,
        tsAccountManager: TSAccountManager,
        unreadReminderManager: UnreadReminderManager,
        usernameEducationManager: UsernameEducationManager,
        usernameLookupManager: UsernameLookupManager,
        usernameValidationManager: UsernameValidationManager,
        wallpaperImageStore: WallpaperImageStore,
        wallpaperStore: WallpaperStore,
    ) {
        self.accountAttributesUpdater = accountAttributesUpdater
        self.accountEntropyPoolManager = accountEntropyPoolManager
        self.aciContactShareNameManager = aciContactShareNameManager
        self.adHocCallRecordManager = adHocCallRecordManager
        self.adminDeleteManager = adminDeleteManager
        self.appExpiry = appExpiry
        self.attachmentContentValidator = attachmentContentValidator
        self.attachmentDownloadManager = attachmentDownloadManager
        self.attachmentDownloadStore = attachmentDownloadStore
        self.attachmentManager = attachmentManager
        self.attachmentStore = attachmentStore
        self.attachmentThumbnailService = attachmentThumbnailService
        self.attachmentBackfillManager = attachmentBackfillManager
        self.attachmentUploadManager = attachmentUploadManager
        self.attachmentValidationBackfillMigrator = attachmentValidationBackfillMigrator
        self.attachmentViewOnceManager = attachmentViewOnceManager
        self.audioWaveformManager = audioWaveformManager
        self.authorMergeHelper = authorMergeHelper
        self.avatarDefaultColorManager = avatarDefaultColorManager
        self.backgroundMessageFetcherFactory = backgroundMessageFetcherFactory
        self.backupArchiveManager = backupArchiveManager
        self.backupAttachmentDownloadProgress = backupAttachmentDownloadProgress
        self.backupAttachmentDownloadStore = backupAttachmentDownloadStore
        self.backupAttachmentDownloadQueueStatusManager = backupAttachmentDownloadQueueStatusManager
        self.backupAttachmentCoordinator = backupAttachmentCoordinator
        self.backupAttachmentUploadProgress = backupAttachmentUploadProgress
        self.backupAttachmentUploadQueueStatusManager = backupAttachmentUploadQueueStatusManager
        self.backupAttachmentUploadStore = backupAttachmentUploadStore
        self.backupExportJobRunner = backupExportJobRunner
        self.backupFailureStateManager = backupFailureStateManager
        self.backupIdService = backupIdService
        self.backupKeyService = backupKeyService
        self.backupListMediaManager = backupListMediaManager
        self.backupListMediaStore = backupListMediaStore
        self.backupRequestManager = backupRequestManager
        self.backupPlanManager = backupPlanManager
        self.backupSubscriptionManager = backupSubscriptionManager
        self.backupTestFlightEntitlementManager = backupTestFlightEntitlementManager
        self.badgeCountFetcher = badgeCountFetcher
        self.callLinkStore = callLinkStore
        self.callRecordDeleteManager = callRecordDeleteManager
        self.callRecordMissedCallManager = callRecordMissedCallManager
        self.callRecordQuerier = callRecordQuerier
        self.callRecordStore = callRecordStore
        self.changePhoneNumberPniManager = changePhoneNumberPniManager
        self.chatColorSettingStore = chatColorSettingStore
        self.chatConnectionManager = chatConnectionManager
        self.chatFolderManager = chatFolderManager
        self.chatFolderStore = chatFolderStore
        self.clockSkewManager = clockSkewManager
        self.contactShareManager = contactShareManager
        self.cron = cron
        self.currentCallProvider = currentCallProvider
        self.databaseChangeObserver = databaseChangeObserver
        self.db = db
        self.decryptionPlaceholderExpirationJob = decryptionPlaceholderExpirationJob
        self.deletedCallRecordExpirationJob = deletedCallRecordExpirationJob
        self.deletedCallRecordStore = deletedCallRecordStore
        self.deleteForMeIncomingSyncMessageManager = deleteForMeIncomingSyncMessageManager
        self.deleteForMeOutgoingSyncMessageManager = deleteForMeOutgoingSyncMessageManager
        self.deviceManager = deviceManager
        self.deviceService = deviceService
        self.deviceSleepManager = deviceSleepManager
        self.deviceStore = deviceStore
        self.disappearingMessagesConfigurationStore = disappearingMessagesConfigurationStore
        self.disappearingMessagesExpirationJob = disappearingMessagesExpirationJob
        self.donationPermitFetcher = donationPermitFetcher
        self.donationReceiptCredentialResultStore = donationReceiptCredentialResultStore
        self.donationSubscriptionManager = donationSubscriptionManager
        self.editManager = editManager
        self.editMessageStore = editMessageStore
        self.favoriteStickerExpirationJob = favoriteStickerExpirationJob
        self.groupCallRecordManager = groupCallRecordManager
        self.groupDataDeletionManager = groupDataDeletionManager
        self.groupMemberUpdater = groupMemberUpdater
        self.groupSendEndorsementStore = groupSendEndorsementStore
        self.groupUpdateInfoMessageInserter = groupUpdateInfoMessageInserter
        self.hiddenStickerPackExpirationJob = hiddenStickerPackExpirationJob
        self.identityKeyMismatchManager = identityKeyMismatchManager
        self.identityManager = identityManager
        self.inactiveLinkedDeviceFinder = inactiveLinkedDeviceFinder
        self.inactivePrimaryDeviceStore = inactivePrimaryDeviceStore
        self.incomingCallEventSyncMessageManager = incomingCallEventSyncMessageManager
        self.incomingCallLogEventSyncMessageManager = incomingCallLogEventSyncMessageManager
        self.incomingPniChangeNumberProcessor = incomingPniChangeNumberProcessor
        self.individualCallRecordManager = individualCallRecordManager
        self.installedStickerPackExpirationJob = installedStickerPackExpirationJob
        self.interactionDeleteManager = interactionDeleteManager
        self.interactionStore = interactionStore
        self.keyTransparencyManager = keyTransparencyManager
        self.lastVisibleInteractionStore = lastVisibleInteractionStore
        self.libsignalNet = libsignalNet
        self.linkAndSyncManager = linkAndSyncManager
        self.linkPreviewManager = linkPreviewManager
        self.linkPreviewSettingStore = linkPreviewSettingStore
        self.linkPreviewSettingManager = linkPreviewSettingManager
        self.accountKeyStore = accountKeyStore
        self.localFileBackupAttachmentRestoreProgress = localFileBackupAttachmentRestoreProgress
        self.localFileBackupExportJobRunner = localFileBackupExportJobRunner
        self.localFileBackupManager = localFileBackupManager
        self.localProfileChecker = localProfileChecker
        self.localUsernameManager = localUsernameManager
        self.mediaBandwidthPreferenceStore = mediaBandwidthPreferenceStore
        self.messageSender = messageSender
        self.messageStickerManager = messageStickerManager
        self.nicknameManager = nicknameManager
        self.notificationPreferencesManager = notificationPreferencesManager
        self.orphanedAttachmentCleaner = orphanedAttachmentCleaner
        self.archivedPaymentStore = archivedPaymentStore
        self.pendingIDEALDonationStore = pendingIDEALDonationStore
        self.phoneNumberDiscoverabilityManager = phoneNumberDiscoverabilityManager
        self.phoneNumberVisibilityFetcher = phoneNumberVisibilityFetcher
        self.pinnedMessageManager = pinnedMessageManager
        self.pinnedMessageExpirationJob = pinnedMessageExpirationJob
        self.pinnedThreadManager = pinnedThreadManager
        self.pinnedThreadStore = pinnedThreadStore
        self.plaintextTakeoutManager = plaintextTakeoutManager
        self.pollMessageManager = pollMessageManager
        self.preKeyManager = preKeyManager
        self.privateStoryThreadDeletionManager = privateStoryThreadDeletionManager
        self.profileBadgeManager = profileBadgeManager
        self.quotedReplyManager = quotedReplyManager
        self.recipientCapabilityStore = recipientCapabilityStore
        self.recipientFetcher = recipientFetcher
        self.recipientHidingManager = recipientHidingManager
        self.recipientIdFinder = recipientIdFinder
        self.recipientManager = recipientManager
        self.recipientMerger = recipientMerger
        self.registrationSessionManager = registrationSessionManager
        self.registrationStateChangeManager = registrationStateChangeManager
        self.remoteReleaseNotesService = remoteReleaseNotesService
        self.searchableNameIndexer = searchableNameIndexer
        self.senderKeySendingManager = senderKeySendingManager
        self.senderKeyStore = senderKeyStore
        self.sentMessageTranscriptReceiver = sentMessageTranscriptReceiver
        self.signalProtocolStoreManager = signalProtocolStoreManager
        self.stickerDownloader = stickerDownloader
        self.stickerManager = stickerManager
        self.storageServiceRecordIkmMigrator = storageServiceRecordIkmMigrator
        self.storyMessageExpirationJob = storyMessageExpirationJob
        self.storyRecipientManager = storyRecipientManager
        self.storyRecipientStore = storyRecipientStore
        self.subscriptionConfigManager = subscriptionConfigManager
        self.svr = svr
        self.svrAuthCredentialManager = svrAuthCredentialManager
        self.svrLocalStorage = svrLocalStorage
        self.threadReplyInfoStore = threadReplyInfoStore
        self.threadDeletionManager = threadDeletionManager
        self.threadMuteManager = threadMuteManager
        self.threadStore = threadStore
        self.tsAccountManager = tsAccountManager
        self.unreadReminderManager = unreadReminderManager
        self.usernameEducationManager = usernameEducationManager
        self.usernameLookupManager = usernameLookupManager
        self.usernameValidationManager = usernameValidationManager
        self.wallpaperImageStore = wallpaperImageStore
        self.wallpaperStore = wallpaperStore
    }
}
