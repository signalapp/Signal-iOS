//
// Copyright 2019 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import SignalRingRTC
import SwiftProtobuf

// MARK: - Record Updater Protocol

protocol StorageServiceRecordUpdater {
    associatedtype IdType
    associatedtype RecordType

    func unknownFields(for record: RecordType) -> UnknownStorage?

    /// Creates a Record that can be put in Storage Service.
    ///
    /// - Parameter localId: The unique identifier of the item being built.
    ///
    /// - Parameter unknownFields: Any unknown fields already present for the
    /// item with this identifier. If there's a value, that value should be
    /// transferred to the result.
    ///
    /// - Parameter transaction: A database transaction.
    ///
    /// - Returns: A record with the values for the item identified by
    /// `localId`. If `localId` doesn't exist, or if `localId` isn't valid,
    /// `nil` is returned. Callers should exclude items which return `nil`.
    func buildRecord(
        for localId: IdType,
        unknownFields: UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> RecordType?

    func buildStorageItem(for record: RecordType) -> StorageService.StorageItem

    /// Updates local device state to match a Record from Storage Service.
    ///
    /// Our general merge philosophy is that the latest value on the service is
    /// always right. There are some edge cases where this could cause user
    /// changes to get blown away, such as if you're changing values
    /// simultaneously on two devices or if you force quit the application
    /// before it has had a chance to sync. To mitigate these issues, we push
    /// changes quickly when they're made (because changes are infrequent).
    ///
    /// If this is unreliable, we could maintain timestamps representing the
    /// remote and local update time for every value we sync. For now, we'd like
    /// to avoid that as it adds its own set of problems.
    ///
    /// - Parameter record: The record that should be merged.
    ///
    /// - Parameter transaction: A database transaction.
    ///
    /// - Returns: A type indicating the result of the merge.
    func mergeRecord(
        _ record: RecordType,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<IdType>
}

enum StorageServiceMergeResult<IdType> {
    /// The merge couldn't be completed because the record is malformed. This
    /// happens most often when the record doesn't have an identifier. For
    /// example, if there's a group record that doesn't specify the group to
    /// which it pertains, it's invalid and should be deleted.
    case invalid

    /// The merge completed successfully.
    /// - Parameter needsUpdate:
    /// Whether or not there are changes on the local device for the merged
    /// item that should be synced.
    /// - Parameter localId:
    /// The "local" identifier for the item that was merged.
    /// - Parameter replacedId:
    /// The identifier of a local item that the merged item replaced, and whose
    /// record should therefore be deleted.
    case merged(needsUpdate: Bool, _ localId: IdType, replacedId: IdType? = nil)
}

// MARK: - Contact Record

struct StorageServiceContact {
    /// Contact records must have at least an ACI or a PNI.
    let serviceIds: AtLeastOneServiceId

    var aci: Aci? { serviceIds.aci }
    var pni: Pni? { serviceIds.pni }

    /// Contact records may have a phone number.
    let phoneNumber: E164?

    /// Contact records may be unregistered.
    let unregisteredAtTimestamp: UInt64?

    init?(aci: Aci?, phoneNumber: E164?, pni: Pni?, unregisteredAtTimestamp: UInt64?) {
        guard let serviceIds = AtLeastOneServiceId(aci: aci, pni: pni) else {
            return nil
        }
        self.serviceIds = serviceIds
        self.phoneNumber = phoneNumber
        self.unregisteredAtTimestamp = unregisteredAtTimestamp
    }

    enum RegistrationStatus {
        case registered
        case unregisteredRecently
        case unregisteredAWhileAgo
    }

    func registrationStatus(currentDate: Date, remoteConfig: RemoteConfig) -> RegistrationStatus {
        switch unregisteredAtTimestamp {
        case .none:
            return .registered

        case .some(let timestamp) where currentDate.timeIntervalSince(Date(millisecondsSince1970: timestamp)) <= remoteConfig.messageQueueTime:
            return .unregisteredRecently

        case .some:
            return .unregisteredAWhileAgo
        }
    }

    fileprivate init?(_ contactRecord: StorageServiceProtoContactRecord) {
        let unregisteredAtTimestamp: UInt64?
        if contactRecord.unregisteredAtTimestamp == 0 {
            unregisteredAtTimestamp = nil // registered
        } else {
            unregisteredAtTimestamp = contactRecord.unregisteredAtTimestamp
        }
        let pni: Pni?
        if let pniBinary = contactRecord.pniBinary {
            pni = UUID(data: pniBinary).map(Pni.init(fromUUID:))
        } else {
            pni = Pni.parseFrom(pniString: contactRecord.pni)
        }
        self.init(
            aci: Aci.parseFrom(
                serviceIdBinary: contactRecord.aciBinary,
                serviceIdString: contactRecord.aci,
            ),
            phoneNumber: E164.expectNilOrValid(stringValue: contactRecord.e164),
            pni: pni,
            unregisteredAtTimestamp: unregisteredAtTimestamp,
        )
    }

    init?(_ signalRecipient: SignalRecipient) {
        let unregisteredAtTimestamp: UInt64?
        if signalRecipient.isRegistered {
            unregisteredAtTimestamp = nil
        } else {
            unregisteredAtTimestamp = (
                signalRecipient.unregisteredAtTimestamp ?? SignalRecipient.Constants.distantPastUnregisteredTimestamp,
            )
        }
        self.init(
            aci: signalRecipient.aci,
            phoneNumber: E164.expectNilOrValid(stringValue: signalRecipient.phoneNumber?.stringValue),
            pni: signalRecipient.pni,
            unregisteredAtTimestamp: unregisteredAtTimestamp,
        )
    }

    func shouldBeInStorageService(currentDate: Date, remoteConfig: RemoteConfig) -> Bool {
        switch registrationStatus(currentDate: currentDate, remoteConfig: remoteConfig) {
        case .registered, .unregisteredRecently:
            return true
        case .unregisteredAWhileAgo:
            return false
        }
    }

    func matchesAnyLocalIdentifier(in localIdentifiers: LocalIdentifiers) -> Bool {
        return localIdentifiers.containsAnyOf(aci: aci, phoneNumber: phoneNumber?.stringValue, pni: pni)
    }
}

class StorageServiceContactRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = RecipientUniqueId
    typealias RecordType = StorageServiceProtoContactRecord

    private let localIdentifiers: LocalIdentifiers
    private let isPrimaryDevice: Bool
    private let authedAccount: AuthedAccount

    private let aciContactShareNameManager: any AciContactShareNameManager
    private let avatarDefaultColorManager: AvatarDefaultColorManager
    private let blockingManager: BlockingManager
    private let contactsManager: OWSContactsManager
    private let identityManager: OWSIdentityManager
    private let nicknameManager: NicknameManager
    private let profileFetcher: any ProfileFetcher
    private let profileManager: OWSProfileManager
    private let recipientStore: RecipientStore
    private let recipientManager: any SignalRecipientManager
    private let recipientMerger: RecipientMerger
    private let recipientHidingManager: RecipientHidingManager
    private let remoteConfigProvider: any RemoteConfigProvider
    private let signalServiceAddressCache: SignalServiceAddressCache
    private let threadMuteManager: ThreadMuteManager
    private let tsAccountManager: TSAccountManager
    private let unreadReminderManager: UnreadReminderManager
    private let usernameLookupManager: UsernameLookupManager

    init(
        localIdentifiers: LocalIdentifiers,
        isPrimaryDevice: Bool,
        authedAccount: AuthedAccount,
        aciContactShareNameManager: any AciContactShareNameManager,
        avatarDefaultColorManager: AvatarDefaultColorManager,
        blockingManager: BlockingManager,
        contactsManager: OWSContactsManager,
        identityManager: OWSIdentityManager,
        nicknameManager: NicknameManager,
        profileFetcher: ProfileFetcher,
        profileManager: OWSProfileManager,
        recipientStore: RecipientStore,
        recipientManager: any SignalRecipientManager,
        recipientMerger: RecipientMerger,
        recipientHidingManager: RecipientHidingManager,
        remoteConfigProvider: any RemoteConfigProvider,
        signalServiceAddressCache: SignalServiceAddressCache,
        threadMuteManager: ThreadMuteManager,
        tsAccountManager: TSAccountManager,
        unreadReminderManager: UnreadReminderManager,
        usernameLookupManager: UsernameLookupManager,
    ) {
        self.localIdentifiers = localIdentifiers
        self.isPrimaryDevice = isPrimaryDevice
        self.authedAccount = authedAccount

        self.aciContactShareNameManager = aciContactShareNameManager
        self.avatarDefaultColorManager = avatarDefaultColorManager
        self.blockingManager = blockingManager
        self.contactsManager = contactsManager
        self.identityManager = identityManager
        self.nicknameManager = nicknameManager
        self.profileFetcher = profileFetcher
        self.profileManager = profileManager
        self.recipientStore = recipientStore
        self.recipientManager = recipientManager
        self.recipientMerger = recipientMerger
        self.recipientHidingManager = recipientHidingManager
        self.remoteConfigProvider = remoteConfigProvider
        self.signalServiceAddressCache = signalServiceAddressCache
        self.threadMuteManager = threadMuteManager
        self.tsAccountManager = tsAccountManager
        self.unreadReminderManager = unreadReminderManager
        self.usernameLookupManager = usernameLookupManager
    }

    func unknownFields(for record: StorageServiceProtoContactRecord) -> UnknownStorage? { record.unknownFields }

    func buildRecord(
        for recipientUniqueId: RecipientUniqueId,
        unknownFields: UnknownStorage?,
        transaction tx: DBReadTransaction,
    ) -> StorageServiceProtoContactRecord? {
        guard let recipient = recipientStore.fetchRecipient(uniqueId: recipientUniqueId, tx: tx) else {
            return nil
        }

        guard let contact = StorageServiceContact(recipient) else {
            return nil
        }

        if contact.matchesAnyLocalIdentifier(in: localIdentifiers) {
            owsFailDebug("Can't create contact with any local identifier")
            return nil
        }

        guard contact.shouldBeInStorageService(currentDate: Date(), remoteConfig: remoteConfigProvider.currentConfig()) else {
            return nil
        }

        var builder = StorageServiceProtoContactRecord.builder()

        /// Helps determine if a username is the best identifier we have for
        /// this address.
        var usernameBetterIdentifierChecker = Usernames.BetterIdentifierChecker(forRecipient: recipient)

        if let aci = contact.aci {
            builder.setAciBinary(aci.serviceIdBinary)
        }
        if let phoneNumber = contact.phoneNumber {
            builder.setE164(phoneNumber.stringValue)
            usernameBetterIdentifierChecker.add(e164: phoneNumber.stringValue)
        }
        if let pni = contact.pni {
            builder.setPniBinary(pni.rawUUID.data)
        }

        if let unregisteredAtTimestamp = contact.unregisteredAtTimestamp {
            builder.setUnregisteredAtTimestamp(unregisteredAtTimestamp)
        }

        // This could be an ACI or a PNI address.
        let anyAddress = SignalServiceAddress(contact.serviceIds.aciOrElsePni)

        let isHidden = recipientHidingManager.isHiddenAddress(anyAddress, tx: tx)
        builder.setHidden(isHidden)
        builder.setWhitelisted(recipient.isWhitelisted && !isHidden)
        builder.setBlocked(recipient.isBlocked)
        builder.setBlockedAtTimestamp(recipient.blockedAt.asMilliseconds)

        // Identity

        if let identityKey = try? identityManager.identityKey(for: contact.serviceIds.aciOrElsePni, tx: tx) {
            builder.setIdentityKey(identityKey.serialize())
        }

        let verificationState = identityManager.verificationState(for: anyAddress, tx: tx)
        builder.setIdentityState(.from(verificationState))

        // Profile

        let userProfile = profileManager.userProfile(for: anyAddress, tx: tx)

        let profileKey = userProfile?.profileKey?.keyData
        let profileGivenName = userProfile?.givenName
        let profileFamilyName = userProfile?.familyName

        if let profileKey {
            builder.setProfileKey(profileKey)
        }

        if let profileGivenName {
            builder.setGivenName(profileGivenName)
            usernameBetterIdentifierChecker.add(profileGivenName: profileGivenName)
        }

        if let profileFamilyName {
            builder.setFamilyName(profileFamilyName)
            usernameBetterIdentifierChecker.add(profileFamilyName: profileFamilyName)
        }

        let systemContact = { () -> SignalAccount? in
            guard let phoneNumber = contact.phoneNumber else {
                return nil
            }
            return contactsManager.fetchSignalAccount(
                forPhoneNumber: phoneNumber.stringValue,
                transaction: tx,
            )
        }()

        if let systemContact {
            // We have a contact for this address, whose name we may want to
            // add to this ContactRecord. We should add it if:
            //
            // - We are a primary device, and this contact is from our local
            //   address book. In this case, we want to let linked devices
            //   know about our "system contact".
            //
            // - We are a linked device, and this is a contact we synced from
            //   the primary device (via a previous ContactRecord). In this
            //   case, we want to preserve the name the primary device
            //   originally uploaded.

            let isPrimary = isPrimaryDevice
            let isPrimaryAndHasLocalContact = isPrimary && systemContact.isFromLocalAddressBook
            let isLinkedAndHasSyncedContact = !isPrimary && !systemContact.isFromLocalAddressBook

            if isPrimaryAndHasLocalContact || isLinkedAndHasSyncedContact {
                let systemGivenName = systemContact.givenName
                builder.setSystemGivenName(systemGivenName)
                usernameBetterIdentifierChecker.add(systemContactGivenName: systemGivenName)

                let systemFamilyName = systemContact.familyName
                builder.setSystemFamilyName(systemFamilyName)
                usernameBetterIdentifierChecker.add(systemContactFamilyName: systemFamilyName)

                let systemNickname = systemContact.nickname
                builder.setSystemNickname(systemNickname)
                usernameBetterIdentifierChecker.add(systemContactNickname: systemNickname)
            }
        }

        if let thread = TSContactThread.getWithContactAddress(anyAddress, transaction: tx) {
            builder.setArchived(thread.isArchived)
            builder.setMarkedUnread(thread.isMarkedUnread)
            builder.setMutedUntilTimestamp(thread.mutedUntilTimestamp)
            builder.setNotifyForCallsIfMuted(StorageServiceProtoOptionalBool(thread.shouldNotifyForCallsWhenMuted))
            builder.setShowUnreadReminders(StorageServiceProtoOptionalBool(thread.shouldNotifyForUnreadRemindersWhenMuted))
        }

        if let aci = contact.aci, let associatedData = StoryFinder.getAssociatedData(forAci: aci, tx: tx) {
            builder.setHideStory(associatedData.isHidden)
        }

        // Username

        let username: String? = {
            // Only add a username to the ContactRecord if we have no other identifiers
            // to display.
            guard let aci = contact.aci, usernameBetterIdentifierChecker.usernameIsBestIdentifier() else {
                return nil
            }
            return usernameLookupManager.fetchUsername(forAci: aci, transaction: tx)
        }()
        if let username {
            builder.setUsername(username)
        }

        // Nickname/note

        if let nicknameRecord = nicknameManager.fetchNickname(for: recipient, tx: tx) {
            var nicknameBuilder = StorageServiceProtoContactRecordName.builder()
            nicknameRecord.givenName.map { nicknameBuilder.setGiven($0) }
            nicknameRecord.familyName.map { nicknameBuilder.setFamily($0) }
            builder.setNickname(nicknameBuilder.buildInfallibly())
            nicknameRecord.note.map { builder.setNote($0) }
        }

        // Name shared by a third party

        if let aciContactShareName = aciContactShareNameManager.fetchName(recipient: recipient, tx: tx) {
            var sharedNameBuilder = StorageServiceProtoContactRecordName.builder()
            aciContactShareName.givenName.map { sharedNameBuilder.setGiven($0) }
            aciContactShareName.familyName.map { sharedNameBuilder.setFamily($0) }
            builder.setSharedName(sharedNameBuilder.buildInfallibly())
        }

        // Avatar color

        builder.setAvatarColor(
            avatarDefaultColorManager.defaultColor(
                useCase: .contact(recipient: recipient),
                tx: tx,
            ).asStorageServiceProtoAvatarColor,
        )

        // Unknown

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }

        return builder.buildInfallibly()
    }

    func buildStorageItem(for record: StorageServiceProtoContactRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .contact), contact: record)
    }

    static func shouldDeferMerge(_ record: StorageServiceProtoContactRecord) -> Bool {
        return StorageServiceContact(record)?.aci == nil
    }

    func mergeRecord(
        _ record: StorageServiceProtoContactRecord,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<RecipientUniqueId> {
        guard let contact = StorageServiceContact(record) else {
            owsFailDebug("Can't merge record with invalid identifiers: hasAci? \(record.hasAci) hasAciBinary? \(record.hasAciBinary) hasPni? \(record.hasPni) hasPniBinary? \(record.hasPniBinary) hasPhoneNumber? \(record.hasE164)")
            return .invalid
        }

        if contact.matchesAnyLocalIdentifier(in: localIdentifiers) {
            owsFailDebug("Can't merge record for the local user") // this should be an AccountRecord
            return .invalid
        }

        var recipient = recipientMerger.applyMergeFromStorageService(
            localIdentifiers: localIdentifiers,
            isPrimaryDevice: isPrimaryDevice,
            serviceIds: contact.serviceIds,
            phoneNumber: contact.phoneNumber,
            tx: transaction,
        )
        if let unregisteredAtTimestamp = contact.unregisteredAtTimestamp {
            recipientManager.markAsUnregisteredAndSave(
                &recipient,
                unregisteredAt: .specificTimeFromOtherDevice(unregisteredAtTimestamp),
                shouldUpdateStorageService: false,
                tx: transaction,
            )
            // For Storage Service, we only perform contact splitting if it's an
            // ACI-only recipient. The recipient returned from
            // `applyMergeFromStorageService` will have our local state, so we
            // explicitly check the remote state here.
            if contact.phoneNumber == nil, contact.pni == nil {
                recipientMerger.splitUnregisteredRecipientIfNeeded(
                    localIdentifiers: localIdentifiers,
                    unregisteredRecipient: &recipient,
                    shouldUpdateStorageService: false,
                    tx: transaction,
                )
            }
        } else {
            recipientManager.markAsRegisteredAndSave(
                &recipient,
                shouldUpdateStorageService: false,
                tx: transaction,
            )
        }

        guard let serviceIds = AtLeastOneServiceId(aci: recipient.aci, pni: recipient.pni) else {
            owsFailDebug("Can't have a merge result without a ServiceId")
            return .invalid
        }

        return _mergeRecord(
            record,
            recipient: &recipient,
            serviceIds: serviceIds,
            // If we merge and don't end up with what's in Storage Service, then it
            // probably means that a linked device is wrong or we've hit a race
            // condition where we learned something that's not yet reflected in Storage
            // Service. When this happens, we should schedule an update to make sure
            // Storage Service knows everything we know.
            needsUpdate:
            recipient.aci != contact.aci
                || E164(recipient.phoneNumber?.stringValue) != contact.phoneNumber
                || recipient.pni != contact.pni
            ,
            tx: transaction,
        )
    }

    private func _mergeRecord(
        _ record: StorageServiceProtoContactRecord,
        recipient: inout SignalRecipient,
        serviceIds: AtLeastOneServiceId,
        needsUpdate: Bool,
        tx: DBWriteTransaction,
    ) -> StorageServiceMergeResult<RecipientUniqueId> {
        var needsUpdate = needsUpdate

        let anyAddress = SignalServiceAddress(serviceIds.aciOrElsePni)

        // Gather some local contact state to do comparisons against.
        let localUserProfile = profileManager.userProfile(for: anyAddress, tx: tx)

        // If our local profile key record differs from what's on the service, use the service's value.
        if let profileKey = record.profileKey, localUserProfile?.profileKey?.keyData != profileKey {
            profileManager.setProfileKeyData(
                profileKey,
                for: serviceIds.aciOrElsePni,
                onlyFillInIfMissing: false,
                shouldFetchProfile: false,
                userProfileWriter: .storageService,
                localIdentifiers: localIdentifiers,
                authedAccount: authedAccount,
                tx: tx,
            )

            // If we have a local profile key for this user but the service doesn't mark it as needing update.
        } else if localUserProfile?.profileKey != nil && !record.hasProfileKey {
            needsUpdate = true
        }

        // Given name can never be cleared, so ignore all info about the profile if
        // there's no given name.
        if record.hasGivenName && (localUserProfile?.givenName != record.givenName || localUserProfile?.familyName != record.familyName) {
            let profileAddress = OWSUserProfile.insertableAddress(
                serviceId: serviceIds.aciOrElsePni,
                localIdentifiers: localIdentifiers,
            )
            let localUserProfile = OWSUserProfile.getOrBuildUserProfile(
                for: profileAddress,
                userProfileWriter: .storageService,
                tx: tx,
            )
            localUserProfile.update(
                givenName: .setTo(record.givenName),
                familyName: .setTo(record.familyName),
                userProfileWriter: .storageService,
                transaction: tx,
            )
        } else if localUserProfile?.givenName != nil && !record.hasGivenName || localUserProfile?.familyName != nil && !record.hasFamilyName {
            needsUpdate = true
        }

        if mergeSystemContactNames(in: record, recipient: recipient, serviceIds: serviceIds, tx: tx) {
            needsUpdate = true
        }

        // If our local identity differs from the service, use the service's value.
        let localIdentityKey = try? identityManager.identityKey(for: serviceIds.aciOrElsePni, tx: tx)
        if let identityKey = record.identityKey.flatMap({ try? IdentityKey(bytes: $0) }) {
            if identityKey != localIdentityKey {
                identityManager.saveIdentityKey(
                    identityKey,
                    for: serviceIds.aciOrElsePni,
                    shouldUpdateStorageService: false,
                    tx: tx,
                )
            }
            // Make sure we fetch this after changing the identity key.
            let identityState = record.identityState.verificationState
            let localIdentityState = identityManager.verificationState(for: anyAddress, tx: tx)
            if identityState != localIdentityState {
                _ = identityManager.setVerificationState(
                    identityState,
                    of: identityKey.publicKey.keyBytes,
                    for: anyAddress,
                    isUserInitiatedChange: false,
                    tx: tx,
                )
            }
        }
        // If we have a local identity for this user but the service doesn't, mark it as needing update.
        if localIdentityKey != nil && !record.hasIdentityKey {
            needsUpdate = true
        }

        // Set our local blocked state to match the remote state. (We do this
        // unconditionally because BlockingManager will ignore redundant requests.)
        if record.blocked {
            blockingManager.addBlockedRecipient(
                &recipient,
                blockedAt: BlockedTimestamp(clamping: record.blockedAtTimestamp),
                blockMode: .storageService,
                tx: tx,
            )
        } else {
            blockingManager.removeBlockedRecipient(
                &recipient,
                wasLocallyInitiated: false,
                tx: tx,
            )
        }

        // If our local hidden state differs from the service state, use the service's value.
        let localIsHidden = recipientHidingManager.isHiddenRecipient(recipientId: recipient.id, tx: tx)
        if record.hidden != localIsHidden {
            if record.hidden {
                recipientHidingManager.addHiddenRecipient(
                    &recipient,
                    inKnownMessageRequestState: false,
                    wasLocallyInitiated: false,
                    tx: tx,
                )
            } else {
                recipientHidingManager.removeHiddenRecipient(
                    &recipient,
                    wasLocallyInitiated: false,
                    tx: tx,
                )
            }
        }

        // Note: It's important to set "blocked" first so that blocked ->
        // whitelisted transitions work properly and so that whitelisted -> blocked
        // transitions schedule a profile key rotation.

        // If our local whitelisted state differs from the service state, use the service's value.
        if record.whitelisted != recipient.isWhitelisted {
            if record.whitelisted {
                profileManager.addRecipientToProfileWhitelist(&recipient, userProfileWriter: .storageService, tx: tx)
            } else {
                _ = profileManager.removeRecipientFromProfileWhitelist(&recipient, userProfileWriter: .storageService, tx: tx)
            }
        }

        let localThread = TSContactThread.getOrCreateThread(withContactAddress: anyAddress, transaction: tx)

        if record.archived != localThread.isArchived {
            localThread.updateWith(isArchived: record.archived, updateStorageService: false, transaction: tx)
        }

        if record.markedUnread != localThread.isMarkedUnread {
            localThread.updateWith(isMarkedUnread: record.markedUnread, updateStorageService: false, transaction: tx)
        }

        if record.mutedUntilTimestamp != localThread.mutedUntilTimestamp {
            threadMuteManager.setMutedUntilTimestamp(record.mutedUntilTimestamp, for: localThread, updateStorageService: false, tx: tx)
        }

        if
            !record.notifyForCallsIfMuted.isUnrecognized,
            record.notifyForCallsIfMuted.boolValue != localThread.shouldNotifyForCallsWhenMuted
        {
            localThread.updateWithShouldNotifyForCallsWhenMuted(record.notifyForCallsIfMuted.boolValue, transaction: tx)
        }

        if
            !record.showUnreadReminders.isUnrecognized,
            record.showUnreadReminders.boolValue != localThread.shouldNotifyForUnreadRemindersWhenMuted
        {
            unreadReminderManager.setShowUnreadReminders(
                record.showUnreadReminders.boolValue,
                thread: localThread,
                updateStorageService: false,
                tx: tx,
            )
        }

        if let aci = serviceIds.aci {
            let localStoryContextAssociatedData = StoryContextAssociatedData.fetchOrDefault(
                sourceContext: .contact(contactAci: aci),
                transaction: tx,
            )
            if record.hideStory != localStoryContextAssociatedData.isHidden {
                localStoryContextAssociatedData.update(updateStorageService: false, isHidden: record.hideStory, transaction: tx)
            }
        }

        if let aci = serviceIds.aci {
            let usernameIsBestIdentifierOnRecord: Bool = {
                var betterIdentifierChecker = Usernames.BetterIdentifierChecker(forRecipient: recipient)

                betterIdentifierChecker.add(e164: record.e164)
                betterIdentifierChecker.add(profileGivenName: record.givenName)
                betterIdentifierChecker.add(profileFamilyName: record.familyName)
                betterIdentifierChecker.add(systemContactGivenName: record.systemGivenName)
                betterIdentifierChecker.add(systemContactFamilyName: record.systemFamilyName)
                betterIdentifierChecker.add(systemContactNickname: record.systemNickname)

                return betterIdentifierChecker.usernameIsBestIdentifier()
            }()

            usernameLookupManager.saveUsername(
                usernameIsBestIdentifierOnRecord ? record.username : nil,
                forAci: aci,
                transaction: tx,
            )
        }

        aciContactShareNameManager.saveName(
            givenName: record.sharedName?.given,
            familyName: record.sharedName?.family,
            recipient: recipient,
            allowOverwrite: true,
            // Don't create a recursive Storage Service sync
            updateStorageService: false,
            tx: tx,
        )

        if record.nickname?.hasGiven == true || record.nickname?.hasFamily == true || record.hasNote {
            let nicknameRecord = NicknameRecord(
                recipient: recipient,
                givenName: record.nickname?.given,
                familyName: record.nickname?.family,
                note: record.note,
            )
            nicknameManager.createOrUpdate(
                nicknameRecord: nicknameRecord,
                // Don't create a recursive Storage Service sync
                updateStorageServiceFor: nil,
                tx: tx,
            )
        } else {
            nicknameManager.deleteNickname(
                recipientRowID: recipient.id,
                // Don't create a recursive Storage Service sync
                updateStorageServiceFor: nil,
                tx: tx,
            )
        }

        if mergeDefaultAvatarColor(in: record, recipient: recipient, tx: tx) {
            needsUpdate = true
        }

        return .merged(needsUpdate: needsUpdate, recipient.uniqueId)
    }

    /// Merge system contact names from this ContactRecord with local state.
    ///
    /// On primary devices, confirms that storage service has the correct
    /// values. On linked devices, system contact data in this ContactRecord
    /// will supercede any existing contact data for the given address.
    ///
    /// - Returns: True if the record in StorageService should be updated. This
    /// can happen on primary devices if StorageService has the wrong system
    /// contact names.
    private func mergeSystemContactNames(
        in record: StorageServiceProtoContactRecord,
        recipient: SignalRecipient,
        serviceIds: AtLeastOneServiceId,
        tx: DBWriteTransaction,
    ) -> Bool {
        // If there's no phone number, there's no system contact. If a phone number
        // is removed, it'll be claimed by another account; if it's not claimed,
        // the merging logic will delete the SignalAccount.
        guard let phoneNumber = recipient.phoneNumber?.stringValue else {
            return false
        }

        let localAccount = contactsManager.fetchSignalAccount(
            forPhoneNumber: phoneNumber,
            transaction: tx,
        )

        if isPrimaryDevice {
            let localContact = localAccount?.isFromLocalAddressBook == true
            let localSystemGivenName = localContact ? localAccount?.givenName : nil
            let localSystemFamilyName = localContact ? localAccount?.familyName : nil
            let localSystemNickname = localContact ? localAccount?.nickname : nil
            // On the primary device, we should mark it as `needsUpdate` if it doesn't match the local state.
            return
                localSystemGivenName != record.systemGivenName
                    || localSystemFamilyName != record.systemFamilyName
                    || localSystemNickname != record.systemNickname

        }

        // Otherwise, we should update the state on linked devices to match.

        let newAccount: SignalAccount?

        let systemFullName = Contact.fullName(
            fromGivenName: record.systemGivenName,
            familyName: record.systemFamilyName,
            nickname: record.systemNickname,
        )
        if let systemFullName {
            // TODO: we should find a way to fill in `multipleAccountLabelText`.
            // This is the string that helps disambiguate when multiple
            // `SignalAccount`s are associated with the same system contact.
            // For example, Alice may have a work and mobile number, both of
            // of which are registered with Signal. This text could be (work)
            // or (mobile), to help disambiguate - otherwise, both Signal
            // accounts will present as just "Alice".
            let multipleAccountLabelText = ""

            newAccount = SignalAccount(
                recipientPhoneNumber: phoneNumber,
                recipientServiceId: serviceIds.aciOrElsePni,
                multipleAccountLabelText: multipleAccountLabelText,
                cnContactId: nil,
                givenName: record.systemGivenName ?? "",
                familyName: record.systemFamilyName ?? "",
                nickname: record.systemNickname ?? "",
                fullName: systemFullName,
                contactAvatarHash: nil,
            )
        } else {
            newAccount = nil
        }

        switch (localAccount, newAccount) {
        case (.some(let oldAccount), .some(let newAccount)) where oldAccount.hasSameContent(newAccount):
            // What we've saved locally matches what Storage Service wants us to save.
            // Don't make any changes.
            break

        default:
            // We *might* have something locally, and there *might* be something in
            // Storage Service. We should make them match, and we should notify about
            // updates if we make any changes. If both are `nil`, we'll fall into this
            // case and `didModifySignalAccount` will remain false.
            var didModifySignalAccount = false
            if let localAccount {
                localAccount.anyRemove(transaction: tx)
                didModifySignalAccount = true
            }
            if let newAccount {
                newAccount.anyInsert(transaction: tx)
                didModifySignalAccount = true
            }
            if didModifySignalAccount {
                contactsManager.didUpdateSignalAccounts(transaction: tx)
            }
            let aciToUpdate = SignalAccount.aciForPhoneNumberVisibilityUpdate(
                oldAccount: localAccount,
                newAccount: newAccount,
            )
            if aciToUpdate != nil {
                // Tell the cache to refresh its state for this recipient. It will check
                // whether or not the number should be visible based on this state and the
                // state of system contacts.
                signalServiceAddressCache.updateRecipient(recipient, tx: tx)
            }
        }

        // We should never set `needsUpdates` from a linked device for system
        // contact names. Linked devices should always update their local state to
        // match Storage Service.
        return false
    }

    /// Merge the default avatar color from this ContactRecord with local state.
    ///
    /// - Returns Whether this record needs updating. For example, the primary
    /// may need to overwrite state set by a linked device.
    private func mergeDefaultAvatarColor(
        in record: StorageServiceProtoContactRecord,
        recipient: SignalRecipient,
        tx: DBWriteTransaction,
    ) -> Bool {
        let localDefaultAvatarColor = avatarDefaultColorManager.defaultColor(
            useCase: .contact(recipient: recipient),
            tx: tx,
        )
        let remoteDefaultAvatarColor = record.avatarColor.flatMap {
            AvatarTheme.from(storageServiceProtoAvatarColor: $0)
        }

        guard localDefaultAvatarColor != remoteDefaultAvatarColor else {
            return false
        }

        if isPrimaryDevice {
            return true
        } else if let remoteDefaultAvatarColor {
            try? avatarDefaultColorManager.persistDefaultColor(
                remoteDefaultAvatarColor,
                recipientRowId: recipient.id,
                tx: tx,
            )
        }

        return false
    }
}

// MARK: -

extension StorageServiceProtoContactRecordIdentityState {
    static func from(_ state: VerificationState) -> StorageServiceProtoContactRecordIdentityState {
        switch state {
        case .verified:
            return .verified
        case .implicit(isAcknowledged: _):
            return .default
        case .noLongerVerified:
            return .unverified
        }
    }

    var verificationState: VerificationState {
        switch self {
        case .verified:
            return .verified
        case .default:
            return .implicit(isAcknowledged: false)
        case .unverified:
            return .noLongerVerified
        case .UNRECOGNIZED:
            owsFailDebug("unrecognized verification state")
            return .implicit(isAcknowledged: false)
        }
    }
}

// MARK: - Group V1 Record

/// A record updater for V1 groups that treats any contained fields as unknown.
///
/// We no longer rely on GroupV1 records from StorageService, as the groups they
/// correspond to are long-defunct. Consequently, this record updater simply
/// treats all fields in the record as unknown, thereby preserving fields any
/// older linked devices may still be parsing without using it ourselves.
///
/// 90 days after all clients are treating GroupV1 records as unknown, we can
/// stop re-uploading the unknown fields - thereby removing those records.
///
/// Eventually, if we no longer care about removing existing unused records, we
/// can remove the GroupV1 record from our protos entirely.
class StorageServiceGroupV1RecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = Data
    typealias RecordType = StorageServiceProtoGroupV1Record

    init() {}

    func unknownFields(for record: StorageServiceProtoGroupV1Record) -> UnknownStorage? { record.unknownFields }

    func buildStorageItem(for record: StorageServiceProtoGroupV1Record) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .groupv1), groupV1: record)
    }

    func buildRecord(
        for groupId: Data,
        unknownFields: UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> StorageServiceProtoGroupV1Record? {
        var builder = StorageServiceProtoGroupV1Record.builder(id: groupId)

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }

        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoGroupV1Record,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<Data> {
        return .merged(needsUpdate: false, record.id)
    }
}

// MARK: - Group V2 Record

class StorageServiceGroupV2RecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = Data
    typealias RecordType = StorageServiceProtoGroupV2Record

    private let authedAccount: AuthedAccount
    private let isPrimaryDevice: Bool

    private let avatarDefaultColorManager: AvatarDefaultColorManager
    private let blockingManager: BlockingManager
    private let groupsV2: GroupsV2
    private let profileManager: ProfileManager
    private let threadMuteManager: ThreadMuteManager
    private let unreadReminderManager: UnreadReminderManager

    init(
        authedAccount: AuthedAccount,
        isPrimaryDevice: Bool,
        avatarDefaultColorManager: AvatarDefaultColorManager,
        blockingManager: BlockingManager,
        groupsV2: GroupsV2,
        profileManager: ProfileManager,
        threadMuteManager: ThreadMuteManager,
        unreadReminderManager: UnreadReminderManager,
    ) {
        self.authedAccount = authedAccount
        self.isPrimaryDevice = isPrimaryDevice

        self.avatarDefaultColorManager = avatarDefaultColorManager
        self.blockingManager = blockingManager
        self.groupsV2 = groupsV2
        self.profileManager = profileManager
        self.threadMuteManager = threadMuteManager
        self.unreadReminderManager = unreadReminderManager
    }

    func unknownFields(for record: StorageServiceProtoGroupV2Record) -> UnknownStorage? { record.unknownFields }

    func buildStorageItem(for record: StorageServiceProtoGroupV2Record) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .groupv2), groupV2: record)
    }

    func buildRecord(
        for masterKeyData: Data,
        unknownFields: UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> StorageServiceProtoGroupV2Record? {
        let masterKey: GroupMasterKey
        do {
            masterKey = try GroupMasterKey(contents: masterKeyData)
        } catch {
            owsFailDebug("can't build record for malformed master key: \(error)")
            return nil
        }

        let secretParams = failIfThrows {
            return try GroupSecretParams.deriveFromMasterKey(groupMasterKey: masterKey)
        }
        let groupId = failIfThrows {
            return try secretParams.getPublicParams().getGroupIdentifier()
        }

        // If we've deleted the GroupRecord, delete the group from Storage Service.
        guard let groupRecord = GroupStore().fetchGroup(forGroupId: groupId, tx: transaction) else {
            return nil
        }

        var builder = StorageServiceProtoGroupV2Record.builder(masterKey: masterKeyData)

        builder.setWhitelisted(groupRecord.isWhitelisted)
        builder.setBlocked(groupRecord.isBlocked)
        builder.setBlockedAtTimestamp(groupRecord.blockedAt.asMilliseconds)

        if let storyContextAssociatedData = StoryFinder.getAssociatedData(forContext: .group(groupId: groupId.serialize()), transaction: transaction) {
            builder.setHideStory(storyContextAssociatedData.isHidden)
        }

        if
            let threadId = groupRecord.threadId,
            let threadUniqueId = TSGroupThread.threadUniqueId(forThreadId: threadId, tx: transaction),
            let groupThread = TSGroupThread.fetchViaCache(uniqueId: threadUniqueId, transaction: transaction)
        {
            builder.setArchived(groupThread.isArchived)
            builder.setMarkedUnread(groupThread.isMarkedUnread)
            builder.setMutedUntilTimestamp(groupThread.mutedUntilTimestamp)
            // TODO: Move this out of the `let groupThread` block.
            if let lastVerifiedGroupNameHash = groupRecord.lastVerifiedGroupNameHash {
                builder.setVerifiedNameHash(lastVerifiedGroupNameHash)
            }
            builder.setNotifyForCallsIfMuted(StorageServiceProtoOptionalBool(groupThread.shouldNotifyForCallsWhenMuted))
            builder.setNotifyForMentionsIfMuted(StorageServiceProtoOptionalBool(groupThread.shouldNotifyForMentionsWhenMuted))
            builder.setNotifyForRepliesIfMuted(StorageServiceProtoOptionalBool(groupThread.shouldNotifyForRepliesWhenMuted))
            builder.setShowUnreadReminders(StorageServiceProtoOptionalBool(groupThread.shouldNotifyForUnreadRemindersWhenMuted))
            builder.setDontNotifyForMentionsIfMuted(groupThread.shouldNotifyForMentionsWhenMuted == false)
            builder.setStorySendMode(groupThread.storyViewMode.storageServiceMode)
        } else if
            let enqueuedRecord = groupsV2.groupRecordPendingStorageServiceRestore(
                masterKeyData: masterKeyData,
                transaction: transaction,
            )
        {
            // We have a record pending restoration from storage service, preserve any
            // of the data that we weren't able to restore yet because the thread
            // record doesn't exist.
            builder.setArchived(enqueuedRecord.archived)
            builder.setMarkedUnread(enqueuedRecord.markedUnread)
            builder.setMutedUntilTimestamp(enqueuedRecord.mutedUntilTimestamp)
            if let verifiedNameHash = enqueuedRecord.verifiedNameHash {
                builder.setVerifiedNameHash(verifiedNameHash)
            }
            builder.setDontNotifyForMentionsIfMuted(enqueuedRecord.dontNotifyForMentionsIfMuted)
            builder.setNotifyForCallsIfMuted(enqueuedRecord.notifyForCallsIfMuted)
            builder.setNotifyForMentionsIfMuted(enqueuedRecord.notifyForMentionsIfMuted)
            builder.setNotifyForRepliesIfMuted(enqueuedRecord.notifyForRepliesIfMuted)
            builder.setShowUnreadReminders(enqueuedRecord.showUnreadReminders)
            builder.setStorySendMode(enqueuedRecord.storySendMode)
        }

        builder.setAvatarColor(
            avatarDefaultColorManager.defaultColor(
                useCase: .group(groupId: groupId.serialize()),
                tx: transaction,
            ).asStorageServiceProtoAvatarColor,
        )

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }

        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoGroupV2Record,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<Data> {
        var needsUpdate = false

        let masterKey = record.masterKey

        let groupContextInfo: GroupV2ContextInfo
        do {
            groupContextInfo = try GroupV2ContextInfo.deriveFrom(masterKeyData: masterKey)
        } catch {
            owsFailDebug("Invalid master key.")
            return .invalid
        }
        let groupId = groupContextInfo.groupId

        // Insert the GroupRecord immediately, even before we've restored the group.
        var localRecord = GroupStore().fetchGroupOrInsert(secretParams: groupContextInfo.groupSecretParams, tx: transaction)

        if
            let threadId = localRecord.threadId,
            let threadUniqueId = TSGroupThread.threadUniqueId(forThreadId: threadId, tx: transaction),
            let groupThread = TSGroupThread.fetchViaCache(uniqueId: threadUniqueId, transaction: transaction)
        {
            let localStorySendMode = groupThread.storyViewMode.storageServiceMode
            if localStorySendMode != record.storySendMode {
                groupThread.updateWithStoryViewMode(.init(storageServiceMode: record.storySendMode), transaction: transaction)
            }

            if
                !record.notifyForCallsIfMuted.isUnrecognized,
                record.notifyForCallsIfMuted.boolValue != groupThread.shouldNotifyForCallsWhenMuted
            {
                groupThread.updateWithShouldNotifyForCallsWhenMuted(record.notifyForCallsIfMuted.boolValue, transaction: transaction)
            }

            let remoteNotifyForRepliesWhenMuted: Bool?
            switch record.notifyForRepliesIfMuted {
            case .unset:
                remoteNotifyForRepliesWhenMuted = nil
            case .true:
                remoteNotifyForRepliesWhenMuted = true
            case .false:
                remoteNotifyForRepliesWhenMuted = false
            case .UNRECOGNIZED:
                // Make it fail the != check to skip it
                remoteNotifyForRepliesWhenMuted = groupThread.shouldNotifyForRepliesWhenMuted
            }

            if remoteNotifyForRepliesWhenMuted != groupThread.shouldNotifyForRepliesWhenMuted {
                groupThread.updateWithShouldNotifyForRepliesWhenMuted(
                    remoteNotifyForRepliesWhenMuted,
                    transaction: transaction,
                )
            }

            let remoteNotifyForMentionsWhenMuted: Bool?
            if record.dontNotifyForMentionsIfMuted {
                // The legacy field wins when the fields disagree: an old client
                // edited it and round-tripped a stale value for the new field.
                remoteNotifyForMentionsWhenMuted = false
                if record.notifyForMentionsIfMuted != .false {
                    needsUpdate = true
                }
            } else {
                // Note that the legacy setting is false here, or "do notify".
                switch record.notifyForMentionsIfMuted {
                case .unset, .UNRECOGNIZED:
                    remoteNotifyForMentionsWhenMuted = nil
                case .true:
                    remoteNotifyForMentionsWhenMuted = true
                case .false:
                    // An old client re-enabled mentions, and round-tripped a stale
                    // value for the new setting.
                    remoteNotifyForMentionsWhenMuted = true
                    needsUpdate = true
                }
            }

            if remoteNotifyForMentionsWhenMuted != groupThread.shouldNotifyForMentionsWhenMuted {
                groupThread.updateWithShouldNotifyForMentionsWhenMuted(
                    remoteNotifyForMentionsWhenMuted,
                    transaction: transaction,
                )
            }

            if
                !record.showUnreadReminders.isUnrecognized,
                record.showUnreadReminders.boolValue != groupThread.shouldNotifyForUnreadRemindersWhenMuted
            {
                unreadReminderManager.setShowUnreadReminders(
                    record.showUnreadReminders.boolValue,
                    thread: groupThread,
                    updateStorageService: false,
                    tx: transaction,
                )
            }

            if record.archived != groupThread.isArchived {
                groupThread.updateWith(isArchived: record.archived, updateStorageService: false, transaction: transaction)
            }

            if record.markedUnread != groupThread.isMarkedUnread {
                groupThread.updateWith(isMarkedUnread: record.markedUnread, updateStorageService: false, transaction: transaction)
            }

            if record.mutedUntilTimestamp != groupThread.mutedUntilTimestamp {
                threadMuteManager.setMutedUntilTimestamp(record.mutedUntilTimestamp, for: groupThread, updateStorageService: false, tx: transaction)
            }
        } else {
            // Save this and re-apply it after we successfully restore the group.
            groupsV2.restoreGroupFromStorageServiceIfNecessary(groupRecord: record, transaction: transaction)
        }

        if let verifiedHash = record.verifiedNameHash, verifiedHash != localRecord.lastVerifiedGroupNameHash {
            localRecord.setLastVerifiedGroupNameHash(verifiedHash, tx: transaction)
        }

        // Set our local blocked state to match the remote state. (We do this
        // unconditionally because BlockingManager will ignore redundant requests.)
        if record.blocked {
            blockingManager.addBlockedGroup(
                &localRecord,
                blockedAt: BlockedTimestamp(clamping: record.blockedAtTimestamp),
                blockMode: .storageService,
                tx: transaction,
            )
        } else {
            blockingManager.removeBlockedGroup(
                &localRecord,
                wasLocallyInitiated: false,
                tx: transaction,
            )
        }

        // Note: It's important to set "blocked" first so that blocked ->
        // whitelisted transitions work properly and so that whitelisted -> blocked
        // transitions schedule a profile key rotation.

        // If our local whitelisted state differs from the service state, use the service's value.
        if record.whitelisted != localRecord.isWhitelisted {
            if record.whitelisted {
                profileManager.addGroupToProfileWhitelist(
                    &localRecord,
                    userProfileWriter: .storageService,
                    tx: transaction,
                )
            } else {
                _ = profileManager.removeGroupFromProfileWhitelist(
                    &localRecord,
                    userProfileWriter: .storageService,
                    tx: transaction,
                )
            }
        }

        let localStoryContextAssociatedData = StoryContextAssociatedData.fetchOrDefault(
            sourceContext: .group(groupId: groupId.serialize()),
            transaction: transaction,
        )
        if record.hideStory != localStoryContextAssociatedData.isHidden {
            localStoryContextAssociatedData.update(updateStorageService: false, isHidden: record.hideStory, transaction: transaction)
        }

        if mergeDefaultAvatarColor(in: record, groupId: groupId, tx: transaction) {
            needsUpdate = true
        }

        return .merged(needsUpdate: needsUpdate, masterKey)
    }

    /// Merge the default avatar color from this GroupV2Record with local state.
    ///
    /// - Returns Whether this record needs updating. For example, the primary
    /// may need to overwrite state set by a linked device.
    private func mergeDefaultAvatarColor(
        in record: StorageServiceProtoGroupV2Record,
        groupId: GroupIdentifier,
        tx: DBWriteTransaction,
    ) -> Bool {
        let localDefaultAvatarColor = avatarDefaultColorManager.defaultColor(
            useCase: .group(groupId: groupId.serialize()),
            tx: tx,
        )
        let remoteDefaultAvatarColor = record.avatarColor.flatMap {
            AvatarTheme.from(storageServiceProtoAvatarColor: $0)
        }

        guard localDefaultAvatarColor != remoteDefaultAvatarColor else {
            return false
        }

        if isPrimaryDevice {
            return true
        } else if let remoteDefaultAvatarColor {
            try? avatarDefaultColorManager.persistDefaultColor(
                remoteDefaultAvatarColor,
                groupId: groupId.serialize(),
                tx: tx,
            )
        }

        return false
    }
}

// MARK: - Account Record

class StorageServiceAccountRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = Void
    typealias RecordType = StorageServiceProtoAccountRecord

    private let localIdentifiers: LocalIdentifiers
    private let isPrimaryDevice: Bool
    private let authedAccount: AuthedAccount

    private let avatarDefaultColorManager: AvatarDefaultColorManager
    private let backupPlanManager: BackupPlanManager
    private let backupSubscriptionManager: BackupSubscriptionManager
    private let donationSubscriptionManager: DonationSubscriptionManager
    private let dmConfigurationStore: DisappearingMessagesConfigurationStore
    private let linkPreviewSettingStore: LinkPreviewSettingStore
    private let localUsernameManager: LocalUsernameManager
    private let notificationPreferencesManager: NotificationPreferencesManager
    private let keyTransparencyManager: KeyTransparencyManager
    private let paymentsHelper: PaymentsHelperSwift
    private let phoneNumberDiscoverabilityManager: PhoneNumberDiscoverabilityManager
    private let pinnedThreadManager: PinnedThreadManager
    private let pinnedThreadStore: PinnedThreadStore
    private let preferences: Preferences
    private let profileManager: OWSProfileManager
    private let receiptManager: OWSReceiptManager
    private let recipientStore: RecipientStore
    private let recipientFetcher: RecipientFetcher
    private let registrationStateChangeManager: RegistrationStateChangeManager
    private let storageServiceManager: StorageServiceManager
    private let systemStoryManager: SystemStoryManagerProtocol
    private let tsAccountManager: TSAccountManager
    private let typingIndicators: TypingIndicators
    private let udManager: OWSUDManager
    private let usernameEducationManager: UsernameEducationManager
    private let adminDeleteManager: AdminDeleteManager
    private let blockingManager: BlockingManager
    private let threadMuteManager: ThreadMuteManager
    private let threadStore: ThreadStore
    private let unreadReminderManager: UnreadReminderManager

    init(
        localIdentifiers: LocalIdentifiers,
        isPrimaryDevice: Bool,
        authedAccount: AuthedAccount,
        avatarDefaultColorManager: AvatarDefaultColorManager,
        backupPlanManager: BackupPlanManager,
        backupSubscriptionManager: BackupSubscriptionManager,
        donationSubscriptionManager: DonationSubscriptionManager,
        dmConfigurationStore: DisappearingMessagesConfigurationStore,
        linkPreviewSettingStore: LinkPreviewSettingStore,
        localUsernameManager: LocalUsernameManager,
        notificationPreferencesManager: NotificationPreferencesManager,
        keyTransparencyManager: KeyTransparencyManager,
        paymentsHelper: PaymentsHelperSwift,
        phoneNumberDiscoverabilityManager: PhoneNumberDiscoverabilityManager,
        pinnedThreadManager: PinnedThreadManager,
        pinnedThreadStore: PinnedThreadStore,
        preferences: Preferences,
        profileManager: OWSProfileManager,
        receiptManager: OWSReceiptManager,
        recipientStore: RecipientStore,
        recipientFetcher: RecipientFetcher,
        registrationStateChangeManager: RegistrationStateChangeManager,
        storageServiceManager: StorageServiceManager,
        systemStoryManager: SystemStoryManagerProtocol,
        tsAccountManager: TSAccountManager,
        typingIndicators: TypingIndicators,
        udManager: OWSUDManager,
        usernameEducationManager: UsernameEducationManager,
        adminDeleteManager: AdminDeleteManager,
        blockingManager: BlockingManager,
        threadMuteManager: ThreadMuteManager,
        threadStore: ThreadStore,
        unreadReminderManager: UnreadReminderManager,
    ) {
        self.localIdentifiers = localIdentifiers
        self.isPrimaryDevice = isPrimaryDevice
        self.authedAccount = authedAccount

        self.avatarDefaultColorManager = avatarDefaultColorManager
        self.backupPlanManager = backupPlanManager
        self.backupSubscriptionManager = backupSubscriptionManager
        self.donationSubscriptionManager = donationSubscriptionManager
        self.dmConfigurationStore = dmConfigurationStore
        self.linkPreviewSettingStore = linkPreviewSettingStore
        self.localUsernameManager = localUsernameManager
        self.notificationPreferencesManager = notificationPreferencesManager
        self.keyTransparencyManager = keyTransparencyManager
        self.paymentsHelper = paymentsHelper
        self.phoneNumberDiscoverabilityManager = phoneNumberDiscoverabilityManager
        self.pinnedThreadManager = pinnedThreadManager
        self.pinnedThreadStore = pinnedThreadStore
        self.preferences = preferences
        self.profileManager = profileManager
        self.receiptManager = receiptManager
        self.recipientStore = recipientStore
        self.recipientFetcher = recipientFetcher
        self.registrationStateChangeManager = registrationStateChangeManager
        self.storageServiceManager = storageServiceManager
        self.systemStoryManager = systemStoryManager
        self.tsAccountManager = tsAccountManager
        self.typingIndicators = typingIndicators
        self.udManager = udManager
        self.usernameEducationManager = usernameEducationManager
        self.adminDeleteManager = adminDeleteManager
        self.blockingManager = blockingManager
        self.threadMuteManager = threadMuteManager
        self.threadStore = threadStore
        self.unreadReminderManager = unreadReminderManager
    }

    func unknownFields(for record: StorageServiceProtoAccountRecord) -> UnknownStorage? { record.unknownFields }

    func buildStorageItem(for record: StorageServiceProtoAccountRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .account), account: record)
    }

    func buildRecord(
        for ignoredId: Void,
        unknownFields: UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> StorageServiceProtoAccountRecord? {
        let tx = transaction
        var builder = StorageServiceProtoAccountRecord.builder()

        let localAddress = localIdentifiers.aciAddress

        let localProfile = profileManager.localUserProfile(tx: transaction)

        if let profileKey = localProfile?.profileKey {
            builder.setProfileKey(profileKey.keyData)
        }

        let localUsernameState = localUsernameManager.usernameState(tx: transaction)
        if let username = localUsernameState.username {
            builder.setUsername(username)

            if let usernameLink = localUsernameState.usernameLink {
                var usernameLinkProtoBuilder = StorageServiceProtoAccountRecordUsernameLink.builder()

                usernameLinkProtoBuilder.setEntropy(usernameLink.entropy.rawValue)
                usernameLinkProtoBuilder.setServerID(usernameLink.handle.data)
                usernameLinkProtoBuilder.setColor(
                    localUsernameManager.usernameLinkQRCodeColor(
                        tx: transaction,
                    ).asProto,
                )

                builder.setUsernameLink(usernameLinkProtoBuilder.buildInfallibly())
            }
        }

        if let profileGivenName = localProfile?.givenName {
            builder.setGivenName(profileGivenName)
        }
        if let profileFamilyName = localProfile?.familyName {
            builder.setFamilyName(profileFamilyName)
        }
        if let profileAvatarUrl = localProfile?.avatarUrl {
            builder.setAvatarURL(profileAvatarUrl)
            builder.setAvatarPath(ProfileAvatarCdn.cdn0.legacyAvatarUrlPathValue(forUrl: profileAvatarUrl))
        }

        if let thread = TSContactThread.getWithContactAddress(localAddress, transaction: transaction) {
            builder.setNoteToSelfArchived(thread.isArchived)
            builder.setNoteToSelfMarkedUnread(thread.isMarkedUnread)
        }

        let readReceiptsEnabled = OWSReceiptManager.areReadReceiptsEnabled(transaction: transaction)
        builder.setReadReceipts(readReceiptsEnabled)

        let storyViewReceiptsEnabled = StoryManager.areViewReceiptsEnabled(tx: transaction)
        builder.setStoryViewReceiptsEnabled(.init(storyViewReceiptsEnabled))

        let sealedSenderIndicatorsEnabled = preferences.shouldShowUnidentifiedDeliveryIndicators(transaction: transaction)
        builder.setSealedSenderIndicators(sealedSenderIndicatorsEnabled)

        let typingIndicatorsEnabled = typingIndicators.areTypingIndicatorsEnabled()
        builder.setTypingIndicators(typingIndicatorsEnabled)

        let proxiedLinkPreviewsEnabled = SSKPreferences.areLegacyLinkPreviewsEnabled(transaction: transaction)
        builder.setProxiedLinkPreviews(proxiedLinkPreviewsEnabled)

        let linkPreviewsEnabled = linkPreviewSettingStore.areLinkPreviewsEnabled(tx: transaction)
        builder.setLinkPreviews(linkPreviewsEnabled)

        let phoneNumberSharingMode = udManager.phoneNumberSharingMode(tx: transaction)
        builder.setPhoneNumberSharingMode(phoneNumberSharingMode.asProtoMode)

        builder.setNotDiscoverableByPhoneNumber(
            !tsAccountManager.phoneNumberDiscoverability(tx: transaction).orDefault.isDiscoverable,
        )

        let pinnedConversationProtos = self.pinnedConversationProtos(transaction: transaction)
        builder.setPinnedConversations(pinnedConversationProtos)

        let preferContactAvatars = SSKPreferences.preferContactAvatars(transaction: transaction)
        builder.setPreferContactAvatars(preferContactAvatars)

        let paymentsState = paymentsHelper.paymentsState
        var paymentsBuilder = StorageServiceProtoAccountRecordPayments.builder()
        paymentsBuilder.setEnabled(paymentsState.isEnabled)
        if let paymentsEntropy = paymentsState.paymentsEntropy {
            paymentsBuilder.setPaymentsEntropy(paymentsEntropy)
        }
        builder.setPayments(paymentsBuilder.buildInfallibly())

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }

        let dmConfiguration = dmConfigurationStore.fetchOrBuildDefault(for: .universal, tx: transaction)
        builder.setUniversalExpireTimer(dmConfiguration.isEnabled ? dmConfiguration.durationSeconds : 0)

        if let customEmojiSet = ReactionManager.customEmojiSet(transaction: transaction) {
            builder.setPreferredReactionEmoji(customEmojiSet)
        }

        if
            let donationSubscriberID = donationSubscriptionManager.getSubscriberID(tx: transaction),
            let donationSubscriberCurrencyCode = donationSubscriptionManager.getSubscriberCurrencyCode(tx: transaction)
        {
            builder.setDonorSubscriberID(donationSubscriberID)
            builder.setDonorSubscriberCurrencyCode(donationSubscriberCurrencyCode)
        }
        builder.setDonorSubscriptionManuallyCancelled(donationSubscriptionManager.userManuallyCancelledSubscription(tx: transaction))

        if let backupSubscriberData = backupSubscriptionManager.getIAPSubscriberData(tx: transaction) {
            var subscriberDataBuilder = StorageServiceProtoAccountRecordIAPSubscriberData.builder()
            subscriberDataBuilder.setSubscriberID(backupSubscriberData.subscriberId)

            switch backupSubscriberData.iapSubscriptionId {
            case .originalTransactionId(let value):
                subscriberDataBuilder.setIapSubscriptionID(.originalTransactionID(value))
            case .purchaseToken(let value):
                subscriberDataBuilder.setIapSubscriptionID(.purchaseToken(value))
            }

            builder.setBackupSubscriberData(subscriberDataBuilder.buildInfallibly())
        }

        builder.setMyStoryPrivacyHasBeenSet(StoryManager.hasSetMyStoriesPrivacy(transaction: transaction))

        builder.setReadOnboardingStory(systemStoryManager.isOnboardingStoryRead(transaction: transaction))
        builder.setViewedOnboardingStory(systemStoryManager.isOnboardingStoryViewed(transaction: transaction))

        builder.setDisplayBadgesOnProfile(donationSubscriptionManager.displayBadgesOnProfile(tx: transaction))

        builder.setKeepMutedChatsArchived(SSKPreferences.shouldKeepMutedChatsArchived(transaction: transaction))

        builder.setStoriesDisabled(!StoryManager.areStoriesEnabled(transaction: transaction))

        builder.setCompletedUsernameOnboarding(
            !usernameEducationManager.shouldShowUsernameEducation(tx: transaction),
        )

        // While-muted notifications
        builder.setNotifyForCallsIfMuted(StorageServiceProtoOptionalBool(notificationPreferencesManager.globalNotifyForCallsWhenMuted(tx: tx)))
        builder.setNotifyForMentionsIfMuted(StorageServiceProtoOptionalBool(notificationPreferencesManager.globalNotifyForMentionsWhenMuted(tx: tx)))
        builder.setNotifyForRepliesIfMuted(StorageServiceProtoOptionalBool(notificationPreferencesManager.globalNotifyForRepliesWhenMuted(tx: tx)))

        builder.setReactionNotifications(StorageServiceProtoOptionalBool(notificationPreferencesManager.areReactionNotificationsEnabled(tx: tx)))

        builder.setShowUnreadReminders(.init(notificationPreferencesManager.globalShowUnreadReminders(tx: tx)))

        builder.setNotifyWhenContactJoins(StorageServiceProtoOptionalBool(notificationPreferencesManager.shouldNotifyOfNewAccounts(tx: tx)))

        // Badge
        builder.setUnreadBadgeType({
            switch notificationPreferencesManager.badgeCountType(tx: tx) {
            case .unreadMessages: .unreadMessages
            case .unreadChats: .unreadChats
            }
        }())
        builder.setIncludeMutedChatsInBadge(StorageServiceProtoOptionalBool(notificationPreferencesManager.includeMutedThreadsInBadgeCount(tx: tx)))

        if
            let localRecipient = recipientStore.fetchRecipient(
                serviceId: localIdentifiers.aci,
                transaction: transaction,
            )
        {
            builder.setAvatarColor(
                avatarDefaultColorManager.defaultColor(
                    useCase: .contact(recipient: localRecipient),
                    tx: transaction,
                ).asStorageServiceProtoAvatarColor,
            )
        }

        let backupLevel: LibSignalClient.BackupLevel? = switch backupPlanManager.backupPlan(tx: transaction) {
        case .disabled, .disabling: nil
        case .free: .free
        case .paid, .paidExpiringSoon, .paidAsTester: .paid
        }
        if let backupLevel {
            builder.setBackupTier(UInt64(backupLevel.rawValue))
        } else {
            // Leave backupTier unset.
        }

        // Note that Storage Service stores the boolean inverted, because of a
        // misunderstanding when we added the field.
        builder.setAutomaticKeyVerificationDisabled(!keyTransparencyManager.isEnabled(tx: transaction))

        builder.setSeenAdminDeleteEducationDialog(adminDeleteManager.adminDeleteEducationReadStatus(tx: transaction))

        if let releaseNotesThread = threadStore.fetchThread(uniqueId: TSReleaseNotesThread.releaseNotesUniqueId, tx: transaction) {
            let isBlocked = blockingManager.isReleaseNotesThreadBlocked(tx: transaction)
            Logger.info("[ReleaseNotes] uploading to storage service: blocked=\(isBlocked), archived=\(releaseNotesThread.isArchived), mutedUntilTimestamp=\(releaseNotesThread.mutedUntilTimestamp)")
            builder.setReleaseNotesChatBlocked(isBlocked)
            builder.setReleaseNotesChatArchived(releaseNotesThread.isArchived)
            builder.setReleaseNotesChatMarkedUnread(releaseNotesThread.isMarkedUnread)
            builder.setReleaseNotesChatMutedUntilTimestamp(releaseNotesThread.mutedUntilTimestamp)
        }
        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoAccountRecord,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<Void> {
        let tx = transaction
        var needsUpdate = false

        let localAddress = localIdentifiers.aciAddress

        // Gather some local contact state to do comparisons against.
        let localUserProfile = profileManager.localUserProfile(tx: transaction)
        let localAvatarUrl = localUserProfile?.avatarUrl
        let remoteAvatarUrl = ProfileAvatarCdn.cdn0.avatarUrl(storedUrl: record.avatarURL, storedPath: record.avatarPath)

        // On the primary device, we only ever want to take the profile key from
        // storage service if we have no record of a local profile. This allows us
        // to restore your profile during onboarding but ensures no other device
        // can ever change the profile key other than the primary device.
        let allowsRemoteProfileKeyChanges = !isPrimaryDevice || (localUserProfile?.givenName?.isEmpty != false && localUserProfile?.loadAvatarImage() == nil)
        if allowsRemoteProfileKeyChanges, let profileKey = record.profileKey, localUserProfile?.profileKey?.keyData != profileKey {
            profileManager.setProfileKeyData(
                profileKey,
                for: localIdentifiers.aci,
                onlyFillInIfMissing: false,
                shouldFetchProfile: true,
                userProfileWriter: .storageService,
                localIdentifiers: localIdentifiers,
                authedAccount: authedAccount,
                tx: transaction,
            )
        } else if localUserProfile?.profileKey != nil && !record.hasProfileKey {
            // If we have a local profile key for this user but the service doesn't, mark it as needing update.
            needsUpdate = true
        }

        // We normalize the names based on what we'd eventually send to the server
        // when uploading our profile. If we don't, then we'd eventually change our
        // profile name when reuploading anyways (this isn't that bad). However! If
        // the normalized version becomes nil/empty, then reuploading would cause
        // us to clear our profile name, and that's bad. Therefore, we must ensure
        // values from Storage Service are valid before accepting them.
        let remoteGivenName = record.givenName
        let remoteFamilyName = record.familyName

        let remoteGivenNameComponent = remoteGivenName.flatMap { OWSUserProfile.NameComponent(truncating: $0) }
        let remoteFamilyNameComponent = remoteFamilyName.flatMap { OWSUserProfile.NameComponent(truncating: $0) }

        let normalizedRemoteGivenName = remoteGivenNameComponent?.stringValue.rawValue
        let normalizedRemoteFamilyName = remoteFamilyNameComponent?.stringValue.rawValue

        // If we had to normalize the values, we need to put the normalized
        // versions back into Storage Service for our other devices. Note: If all
        // of our linked devices are properly enforcing the name length limits &
        // stripping behaviors, this should be impossible.
        if remoteGivenName != normalizedRemoteGivenName || remoteFamilyName != normalizedRemoteFamilyName {
            needsUpdate = true
        }

        // Given name can never be cleared, so ignore all info about the profile if
        // there's no given name.
        if
            let normalizedRemoteGivenName,
            localUserProfile?.givenName != normalizedRemoteGivenName
            || localUserProfile?.familyName != normalizedRemoteFamilyName
            || localAvatarUrl != remoteAvatarUrl
        {
            let localUserProfile = OWSUserProfile.getOrBuildUserProfileForLocalUser(
                userProfileWriter: .storageService,
                tx: transaction,
            )
            localUserProfile.update(
                givenName: .setTo(normalizedRemoteGivenName),
                familyName: .setTo(normalizedRemoteFamilyName),
                avatarUrl: .setTo(remoteAvatarUrl),
                userProfileWriter: .storageService,
                transaction: transaction,
            )
            transaction.addSyncCompletion { [authedAccount, profileManager] in
                Task {
                    do {
                        try await profileManager.downloadAndDecryptLocalUserAvatarIfNeeded(authedAccount: authedAccount)
                    } catch {
                        // Log only domain/code; the raw error's userInfo can
                        // contain the avatar CDN URL.
                        Logger.warn("Couldn't download local avatar: \(error.shortDescription)")
                    }
                }
            }
        } else if
            localUserProfile?.givenName != nil && !record.hasGivenName
            || localUserProfile?.familyName != nil && !record.hasFamilyName
            || localAvatarUrl != nil && !record.hasAvatarURL
        {
            needsUpdate = true
        }

        if record.hasAvatarURL, record.avatarURL != remoteAvatarUrl {
            // Older clients that do not know about `avatarURL` may change just `avatarPath`.
            // If this happens, update the record to bring the two fields back in sync.
            needsUpdate = true
        }

        if let remoteUsername = record.username {
            if
                let remoteUsernameLinkProto = record.usernameLink,
                let remoteUsernameLinkProtoHandleData = remoteUsernameLinkProto.serverID,
                let remoteUsernameLinkProtoHandle = UUID(data: remoteUsernameLinkProtoHandleData),
                let remoteUsernameLinkProtoEntropyData = remoteUsernameLinkProto.entropy,
                let remoteUsernameLinkProtoEntropy = try? UsernameLink.Entropy(rawValue: remoteUsernameLinkProtoEntropyData)
            {
                let remoteUsernameLink = UsernameLink(
                    handle: remoteUsernameLinkProtoHandle,
                    entropy: remoteUsernameLinkProtoEntropy,
                )
                localUsernameManager.setLocalUsername(
                    username: remoteUsername,
                    usernameLink: remoteUsernameLink,
                    tx: transaction,
                )

                localUsernameManager.setUsernameLinkQRCodeColor(
                    color: QRCodeColor(proto: remoteUsernameLinkProto.color),
                    tx: transaction,
                )
            } else {
                localUsernameManager.setLocalUsernameWithCorruptedLink(
                    username: remoteUsername,
                    tx: transaction,
                )
            }
        } else {
            localUsernameManager.clearLocalUsername(tx: transaction)
        }

        let localThread = TSContactThread.getOrCreateThread(withContactAddress: localAddress, transaction: transaction)

        if record.noteToSelfArchived != localThread.isArchived {
            localThread.updateWith(isArchived: record.noteToSelfArchived, updateStorageService: false, transaction: transaction)
        }

        if record.noteToSelfMarkedUnread != localThread.isMarkedUnread {
            localThread.updateWith(isMarkedUnread: record.noteToSelfMarkedUnread, updateStorageService: false, transaction: transaction)
        }

        let localReadReceiptsEnabled = OWSReceiptManager.areReadReceiptsEnabled(transaction: transaction)
        if record.readReceipts != localReadReceiptsEnabled {
            receiptManager.setAreReadReceiptsEnabled(record.readReceipts, transaction: transaction)
        }

        let localViewReceiptsEnabled = StoryManager.areViewReceiptsEnabled(tx: transaction)
        if let storyViewReceiptsEnabled = record.storyViewReceiptsEnabled.boolValue {
            if storyViewReceiptsEnabled != localViewReceiptsEnabled {
                StoryManager.setAreViewReceiptsEnabled(storyViewReceiptsEnabled, shouldUpdateStorageService: false, tx: transaction)
            }
        } else {
            needsUpdate = true
        }

        let sealedSenderIndicatorsEnabled = preferences.shouldShowUnidentifiedDeliveryIndicators(transaction: transaction)
        if record.sealedSenderIndicators != sealedSenderIndicatorsEnabled {
            preferences.setShouldShowUnidentifiedDeliveryIndicators(record.sealedSenderIndicators, transaction: transaction)
        }

        let typingIndicatorsEnabled = typingIndicators.areTypingIndicatorsEnabled()
        if record.typingIndicators != typingIndicatorsEnabled {
            typingIndicators.setTypingIndicatorsEnabled(value: record.typingIndicators, transaction: transaction)
        }

        let linkPreviewsEnabled = linkPreviewSettingStore.areLinkPreviewsEnabled(tx: transaction)
        if record.linkPreviews != linkPreviewsEnabled {
            linkPreviewSettingStore.setAreLinkPreviewsEnabled(record.linkPreviews, tx: transaction)
        }

        let proxiedLinkPreviewsEnabled = SSKPreferences.areLegacyLinkPreviewsEnabled(transaction: transaction)
        if record.proxiedLinkPreviews != proxiedLinkPreviewsEnabled {
            SSKPreferences.setAreLegacyLinkPreviewsEnabled(record.proxiedLinkPreviews, transaction: transaction)
        }

        let localPhoneNumberSharingMode = udManager.phoneNumberSharingMode(tx: transaction)
        if record.phoneNumberSharingMode != localPhoneNumberSharingMode.asProtoMode {
            if let localMode = record.phoneNumberSharingMode.asLocalMode {
                udManager.setPhoneNumberSharingMode(localMode, updateStorageServiceAndProfile: false, tx: transaction)
            } else {
                Logger.error("Unknown phone number sharing mode \(String(describing: record.phoneNumberSharingMode))")
            }
        }

        let oldIsDiscoverable = tsAccountManager.phoneNumberDiscoverability(tx: transaction)?.isDiscoverable
        let newIsDiscoverable = !record.notDiscoverableByPhoneNumber && localIdentifiers.hasPhoneNumber
        if newIsDiscoverable != oldIsDiscoverable {
            phoneNumberDiscoverabilityManager.setPhoneNumberDiscoverability(
                newIsDiscoverable ? .everybody : .nobody,
                updateAccountAttributes: false,
                updateStorageService: false,
                authedAccount: authedAccount,
                tx: transaction,
            )
        }

        let releaseNotesThread: TSReleaseNotesThread
        if let _releaseNotesThread = threadStore.fetchThread(uniqueId: TSReleaseNotesThread.releaseNotesUniqueId, tx: transaction) as? TSReleaseNotesThread {
            releaseNotesThread = _releaseNotesThread
        } else {
            releaseNotesThread = TSReleaseNotesThread.createReleaseNotes(transaction: transaction)
        }

        processPinnedConversationsProto(
            record.pinnedConversations,
            releaseNotesThread: releaseNotesThread,
            transaction: transaction,
        )

        let localPrefersContactAvatars = SSKPreferences.preferContactAvatars(transaction: transaction)
        if record.preferContactAvatars != localPrefersContactAvatars {
            SSKPreferences.setPreferContactAvatars(
                record.preferContactAvatars,
                updateStorageService: false,
                transaction: transaction,
            )
        }

        let localPaymentsState = paymentsHelper.paymentsState
        let servicePaymentsState = PaymentsState.build(
            arePaymentsEnabled: record.payments?.enabled ?? false,
            paymentsEntropy: record.payments?.paymentsEntropy,
        )
        if localPaymentsState != servicePaymentsState {
            let mergedPaymentsState = PaymentsState.build(
                // Honor "arePaymentsEnabled" from the service.
                arePaymentsEnabled: servicePaymentsState.isEnabled,
                // Prefer paymentsEntropy from service, but try to retain local paymentsEntropy otherwise.
                paymentsEntropy: servicePaymentsState.paymentsEntropy ?? localPaymentsState.paymentsEntropy,
            )
            paymentsHelper.setPaymentsState(
                mergedPaymentsState,
                originatedLocally: false,
                transaction: transaction,
            )
        }

        let remoteExpireToken: DisappearingMessageToken = .token(forProtoExpireTimerSeconds: record.universalExpireTimer)
        dmConfigurationStore.setUniversalTimer(token: remoteExpireToken, tx: transaction)

        if !record.preferredReactionEmoji.isEmpty {
            // Treat new preferred emoji as a full source of truth (if not empty). Note
            // that we aren't doing any validation up front, which may be important if
            // another platform supports an emoji we don't (say, because a new version
            // of Unicode has come out). We deal with this when the custom set is read.
            ReactionManager.setCustomEmojiSet(record.preferredReactionEmoji, transaction: transaction)
        }

        if
            let donationSubscriberId = record.donorSubscriberID,
            let donationSubscriberCurrencyCode = record.donorSubscriberCurrencyCode
        {
            if donationSubscriberId != donationSubscriptionManager.getSubscriberID(tx: transaction) {
                donationSubscriptionManager.setSubscriberID(donationSubscriberId, tx: transaction)
            }

            if donationSubscriberCurrencyCode != donationSubscriptionManager.getSubscriberCurrencyCode(tx: transaction) {
                donationSubscriptionManager.setSubscriberCurrencyCode(donationSubscriberCurrencyCode, tx: transaction)
            }
        }

        let localDonationSubscriptionManuallyCancelled = donationSubscriptionManager.userManuallyCancelledSubscription(tx: transaction)
        if localDonationSubscriptionManuallyCancelled != record.donorSubscriptionManuallyCancelled {
            donationSubscriptionManager.setUserManuallyCancelledSubscription(
                record.donorSubscriptionManuallyCancelled,
                updateStorageService: false,
                tx: transaction,
            )
        }

        if
            let backupSubscriberData = record.backupSubscriberData,
            let subscriberId = backupSubscriberData.subscriberID,
            let iapSubscriptionIdProto = backupSubscriberData.iapSubscriptionID
        {
            typealias IAPSubscriberData = BackupSubscription.IAPSubscriberData

            let iapSubscriptionId: IAPSubscriberData.IAPSubscriptionId
            switch iapSubscriptionIdProto {
            case .originalTransactionID(let value):
                iapSubscriptionId = .originalTransactionId(value)
            case .purchaseToken(let value):
                iapSubscriptionId = .purchaseToken(value)
            }

            backupSubscriptionManager.restoreIAPSubscriberData(
                IAPSubscriberData(
                    subscriberId: subscriberId,
                    iapSubscriptionId: iapSubscriptionId,
                ),
                tx: transaction,
            )
        }

        let localDisplayBadgesOnProfile = donationSubscriptionManager.displayBadgesOnProfile(tx: transaction)
        if localDisplayBadgesOnProfile != record.displayBadgesOnProfile {
            donationSubscriptionManager.setDisplayBadgesOnProfile(
                record.displayBadgesOnProfile,
                updateStorageService: false,
                tx: transaction,
            )
        }

        let localKeepMutedChatsArchived = SSKPreferences.shouldKeepMutedChatsArchived(transaction: transaction)
        if localKeepMutedChatsArchived != record.keepMutedChatsArchived {
            SSKPreferences.setShouldKeepMutedChatsArchived(record.keepMutedChatsArchived, transaction: transaction)
        }

        let localHasSetMyStoriesPrivacy = StoryManager.hasSetMyStoriesPrivacy(transaction: transaction)
        if !localHasSetMyStoriesPrivacy, record.myStoryPrivacyHasBeenSet {
            StoryManager.setHasSetMyStoriesPrivacy(true, shouldUpdateStorageService: false, transaction: transaction)
        }

        let localHasReadOnboardingStory = systemStoryManager.isOnboardingStoryRead(transaction: transaction)
        if !localHasReadOnboardingStory, record.readOnboardingStory {
            systemStoryManager.setHasReadOnboardingStory(transaction: transaction, updateStorageService: false)
        }

        let localHasViewedOnboardingStory = systemStoryManager.isOnboardingStoryViewed(transaction: transaction)
        if !localHasViewedOnboardingStory, record.viewedOnboardingStory {
            try? systemStoryManager.setHasViewedOnboardingStory(source: .otherDevice, transaction: transaction)
        }

        let localStoriesDisabled = !StoryManager.areStoriesEnabled(transaction: transaction)
        if localStoriesDisabled != record.storiesDisabled {
            StoryManager.setAreStoriesEnabled(!record.storiesDisabled, shouldUpdateStorageService: false, transaction: transaction)
        }

        let hasCompletedUsernameOnboarding = !usernameEducationManager.shouldShowUsernameEducation(tx: transaction)
        if !hasCompletedUsernameOnboarding, record.completedUsernameOnboarding {
            usernameEducationManager.setShouldShowUsernameEducation(
                false,
                tx: transaction,
            )
        }

        // MARK: Notifications

        func setIfMismatched(
            localValue: Bool,
            recordValue: StorageServiceProtoOptionalBool,
            setter: (_ newValue: Bool, _ updateStorageService: Bool, _ tx: DBWriteTransaction) -> Void,
        ) {
            switch recordValue {
            case .unset:
                needsUpdate = true
            case .true:
                if !localValue {
                    setter(true, false, tx)
                }
            case .false:
                if localValue {
                    setter(false, false, tx)
                }
            case .UNRECOGNIZED:
                break
            }
        }

        // While-muted notifications
        setIfMismatched(
            localValue: notificationPreferencesManager.globalNotifyForCallsWhenMuted(tx: tx),
            recordValue: record.notifyForCallsIfMuted,
            setter: notificationPreferencesManager.setGlobalNotifyForCallsWhenMuted(_:updateStorageService:tx:),
        )
        setIfMismatched(
            localValue: notificationPreferencesManager.globalNotifyForMentionsWhenMuted(tx: tx),
            recordValue: record.notifyForMentionsIfMuted,
            setter: notificationPreferencesManager.setGlobalNotifyForMentionsWhenMuted(_:updateStorageService:tx:),
        )
        setIfMismatched(
            localValue: notificationPreferencesManager.globalNotifyForRepliesWhenMuted(tx: tx),
            recordValue: record.notifyForRepliesIfMuted,
            setter: notificationPreferencesManager.setGlobalNotifyForRepliesWhenMuted(_:updateStorageService:tx:),
        )

        setIfMismatched(
            localValue: notificationPreferencesManager.areReactionNotificationsEnabled(tx: tx),
            recordValue: record.reactionNotifications,
            setter: notificationPreferencesManager.setAreReactionNotificationsEnabled(_:updateStorageService:tx:),
        )

        setIfMismatched(
            localValue: notificationPreferencesManager.globalShowUnreadReminders(tx: tx),
            recordValue: record.showUnreadReminders,
            setter: unreadReminderManager.setGlobalShowUnreadReminders(_:updateStorageService:tx:),
        )

        setIfMismatched(
            localValue: notificationPreferencesManager.shouldNotifyOfNewAccounts(tx: tx),
            recordValue: record.notifyWhenContactJoins,
            setter: notificationPreferencesManager.setShouldNotifyOfNewAccounts(_:updateStorageService:tx:),
        )

        // Badge
        setIfMismatched(
            localValue: notificationPreferencesManager.includeMutedThreadsInBadgeCount(tx: tx),
            recordValue: record.includeMutedChatsInBadge,
            setter: notificationPreferencesManager.setIncludeMutedThreadsInBadgeCount(_:updateStorageService:tx:),
        )
        let localBadgeCountType = notificationPreferencesManager.badgeCountType(tx: tx)
        switch record.unreadBadgeType {
        case .unknownBadgeType:
            needsUpdate = true
        case .unreadMessages:
            if localBadgeCountType != .unreadMessages {
                notificationPreferencesManager.setBadgeCountType(
                    .unreadMessages,
                    updateStorageService: false,
                    tx: tx,
                )
            }
        case .unreadChats:
            if localBadgeCountType != .unreadChats {
                notificationPreferencesManager.setBadgeCountType(
                    .unreadChats,
                    updateStorageService: false,
                    tx: tx,
                )
            }
        case .UNRECOGNIZED:
            break
        }

        mergeBackupPlan(in: record, tx: transaction)

        if mergeDefaultAvatarColor(in: record, tx: transaction) {
            needsUpdate = true
        }

        // Note that Storage Service stores the boolean inverted, because of a
        // misunderstanding when we added the field.
        let localKeyTransparencyEnabled = keyTransparencyManager.isEnabled(tx: transaction)
        let remoteKeyTransparencyEnabled = !record.automaticKeyVerificationDisabled
        if localKeyTransparencyEnabled != remoteKeyTransparencyEnabled {
            keyTransparencyManager.setIsEnabled(
                remoteKeyTransparencyEnabled,
                updateStorageService: false,
                tx: transaction,
            )
        }

        let localAdminDeleteEducationRead = adminDeleteManager.adminDeleteEducationReadStatus(tx: transaction)
        if !localAdminDeleteEducationRead, record.seenAdminDeleteEducationDialog {
            adminDeleteManager.setAdminDeleteEducationRead(tx: transaction, updateStorageService: false)
        }

        let localReleaseNotesBlocked = blockingManager.isReleaseNotesThreadBlocked(tx: transaction)
        if
            let newReleaseNotesBlocked = record.releaseNotesChatBlocked,
            localReleaseNotesBlocked != newReleaseNotesBlocked
        {
            Logger.info("[ReleaseNotes] blocked changing: \(localReleaseNotesBlocked) -> \(newReleaseNotesBlocked)")
            if newReleaseNotesBlocked {
                blockingManager.addBlockedReleaseNotesThread(thread: releaseNotesThread, blockMode: .storageService, transaction: transaction)
            } else {
                blockingManager.removeBlockedReleaseNotesThread(thread: releaseNotesThread, wasLocallyInitiated: false, transaction: transaction)
            }
        }

        var updatedMutedTimestampValue: UInt64? = nil
        var updatedArchivedValue: Bool? = nil
        var updatedUnreadValue: Bool? = nil

        if
            let recordMutedUntilTimestamp = record.releaseNotesChatMutedUntilTimestamp,
            recordMutedUntilTimestamp != releaseNotesThread.mutedUntilTimestamp
        {
            Logger.info("[ReleaseNotes] mutedUntilTimestamp changing: \(releaseNotesThread.mutedUntilTimestamp) -> \(recordMutedUntilTimestamp)")
            updatedMutedTimestampValue = recordMutedUntilTimestamp
        }

        if
            let recordArchived = record.releaseNotesChatArchived,
            recordArchived != releaseNotesThread.isArchived
        {
            Logger.info("[ReleaseNotes] archived changing: \(releaseNotesThread.isArchived) -> \(recordArchived)")
            updatedArchivedValue = recordArchived
        }

        if
            let recordUnread = record.releaseNotesChatMarkedUnread,
            recordUnread != releaseNotesThread.isMarkedUnread
        {
            updatedUnreadValue = recordUnread
        }

        releaseNotesThread.updateWith(
            isArchived: updatedArchivedValue,
            isMarkedUnread: updatedUnreadValue,
            updateStorageService: false,
            transaction: transaction,
        )
        if let updatedMutedTimestampValue {
            threadMuteManager.setMutedUntilTimestamp(
                updatedMutedTimestampValue,
                for: releaseNotesThread,
                updateStorageService: false,
                tx: transaction,
            )
        }

        return .merged(needsUpdate: needsUpdate, ())
    }

    private func mergeBackupPlan(
        in record: StorageServiceProtoAccountRecord,
        tx: DBWriteTransaction,
    ) {
        guard !isPrimaryDevice else {
            // Never set the BackupPlan on a primary via Storage Service.
            return
        }

        if let backupTierRawValue = record.backupTier {
            if
                let backupTierUInt8 = UInt8(exactly: backupTierRawValue),
                let backupLevel = LibSignalClient.BackupLevel(rawValue: backupTierUInt8)
            {
                backupPlanManager.setBackupPlan(fromStorageService: backupLevel, tx: tx)
            } else {
                let logger = PrefixedLogger(prefix: "[Backups]")
                logger.warn("Ignoring backupTier value: \(backupTierRawValue)")
            }
        } else {
            backupPlanManager.setBackupPlan(fromStorageService: nil, tx: tx)
        }
    }

    /// Merge the default avatar color from this AccountRecord with local state.
    ///
    /// - Returns Whether this record needs updating. For example, the primary
    /// may need to overwrite state set by a linked device.
    private func mergeDefaultAvatarColor(
        in record: StorageServiceProtoAccountRecord,
        tx: DBWriteTransaction,
    ) -> Bool {
        guard
            let localRecipient = recipientStore.fetchRecipient(
                serviceId: localIdentifiers.aci,
                transaction: tx,
            )
        else {
            return false
        }

        let localDefaultAvatarColor = avatarDefaultColorManager.defaultColor(
            useCase: .contact(recipient: localRecipient),
            tx: tx,
        )
        let remoteDefaultAvatarColor = record.avatarColor.flatMap {
            AvatarTheme.from(storageServiceProtoAvatarColor: $0)
        }

        guard localDefaultAvatarColor != remoteDefaultAvatarColor else {
            return false
        }

        if isPrimaryDevice {
            return true
        } else if let remoteDefaultAvatarColor {
            try? avatarDefaultColorManager.persistDefaultColor(
                remoteDefaultAvatarColor,
                recipientRowId: localRecipient.id,
                tx: tx,
            )
        }

        return false
    }
}

// MARK: -

extension Optional where Wrapped == PhoneNumberSharingMode {
    var asProtoMode: StorageServiceProtoAccountRecordPhoneNumberSharingMode {
        switch self {
        case .none: return .unknown
        case .nobody: return .nobody
        case .everybody: return .everybody
        }
    }
}

extension StorageServiceProtoAccountRecordPhoneNumberSharingMode {
    var asLocalMode: PhoneNumberSharingMode? {
        switch self {
        case .unknown: return nil
        case .everybody: return .everybody
        case .nobody: return .nobody
        default:
            owsFailDebug("unexpected case \(self)")
            return nil
        }
    }
}

// MARK: -

extension StorageServiceAccountRecordUpdater {

    private func processPinnedConversationsProto(
        _ pinnedConversations: [StorageServiceProtoAccountRecordPinnedConversation],
        releaseNotesThread: TSReleaseNotesThread,
        transaction tx: DBWriteTransaction,
    ) {
        if pinnedConversations.count > PinnedThreads.maxPinnedThreads {
            Logger.warn("Received unexpected number of pinned threads (\(pinnedConversations.count))")
        }

        var pinnedThreadIds = [PinnedThreadId]()
        for pinnedConversation in pinnedConversations {
            let thread: TSThread?
            switch pinnedConversation.identifier {
            case .contact(let contact)?:
                let serviceId = ServiceId.parseFrom(
                    serviceIdBinary: contact.serviceIDBinary,
                    serviceIdString: contact.serviceID,
                )
                let recipient: SignalRecipient
                if let aci = serviceId as? Aci {
                    recipient = recipientFetcher.fetchOrCreate(serviceId: aci, tx: tx)
                } else if let phoneNumber = E164(contact.e164) {
                    recipient = recipientFetcher.fetchOrCreate(phoneNumber: phoneNumber, tx: tx)
                } else if let pni = serviceId as? Pni {
                    recipient = recipientFetcher.fetchOrCreate(serviceId: pni, tx: tx)
                } else {
                    owsFailDebug("dropping pinned recipient with invalid address")
                    continue
                }
                pinnedThreadIds.append(.recipientId(recipient.id))
                thread = TSContactThread.getOrCreateThread(withContactAddress: recipient.address, transaction: tx)
            case .groupMasterKey(let masterKeyData)?:
                guard let masterKey = try? GroupMasterKey(contents: masterKeyData) else {
                    owsFailDebug("dropping pinned group with invalid master key")
                    continue
                }
                let contextInfo = GroupV2ContextInfo.deriveFrom(masterKey: masterKey)
                let groupId = contextInfo.groupId
                thread = threadStore.fetchThread(forGroupId: groupId, tx: tx)
                pinnedThreadIds.append(.groupId(groupId.serialize()))
            case .legacyGroupID(let groupId)?:
                thread = threadStore.fetchThread(forGroupIdData: groupId, tx: tx)
                pinnedThreadIds.append(.groupId(groupId))
            case .releaseNotes:
                thread = releaseNotesThread
                pinnedThreadIds.append(.releaseNotes)
            case nil:
                continue
            }
            // If the thread exists, make sure it's visible.
            thread?.updateWithShouldThreadBeVisible(true, transaction: tx)
        }

        pinnedThreadManager.setPinnedThreadIds(pinnedThreadIds, updateStorageService: false, tx: tx)
    }

    private func pinnedConversationProtos(
        transaction tx: DBReadTransaction,
    ) -> [StorageServiceProtoAccountRecordPinnedConversation] {
        let pinnedThreads = pinnedThreadStore.fetchPinnedThreadRecords(tx: tx)

        var pinnedConversationProtos = [StorageServiceProtoAccountRecordPinnedConversation]()
        for pinnedThread in pinnedThreads {
            var pinnedConversationBuilder = StorageServiceProtoAccountRecordPinnedConversation.builder()

            switch pinnedThread.threadId {
            case .groupId(let _groupId):
                switch try? AnyGroupIdentifier.parseFrom(_groupId) {
                case .V2(let groupId):
                    let groupRecord = GroupStore().fetchGroup(forGroupId: groupId, tx: tx)
                    guard let groupRecord, let secretParams = groupRecord.deriveSecretParams() else {
                        Logger.warn("skipping pinned group without secret params")
                        continue
                    }
                    let masterKey = failIfThrows { try secretParams.getMasterKey() }
                    pinnedConversationBuilder.setIdentifier(.groupMasterKey(masterKey.serialize()))
                case .V1(let groupId):
                    pinnedConversationBuilder.setIdentifier(.legacyGroupID(groupId.rawValue))
                case nil:
                    owsFailDebug("malformed pinned group id")
                    pinnedConversationBuilder.setIdentifier(.legacyGroupID(_groupId))
                }
            case .recipientId(let recipientId):
                let recipient = recipientStore.fetchRecipient(rowId: recipientId, tx: tx)
                var contactBuilder = StorageServiceProtoAccountRecordPinnedConversationContact.builder()
                if let aci = recipient?.aci {
                    contactBuilder.setServiceIDBinary(aci.serviceIdBinary)
                } else if let phoneNumber = recipient?.phoneNumber {
                    contactBuilder.setE164(phoneNumber.stringValue)
                } else if let pni = recipient?.pni {
                    contactBuilder.setServiceIDBinary(pni.serviceIdBinary)
                } else {
                    owsFailDebug("missing all identifiers for pinned recipient")
                }
                pinnedConversationBuilder.setIdentifier(.contact(contactBuilder.buildInfallibly()))
            case .releaseNotes:
                let releaseNotesBuilder = StorageServiceProtoAccountRecordPinnedConversationReleaseNotes.builder()
                pinnedConversationBuilder.setIdentifier(.releaseNotes(releaseNotesBuilder.buildInfallibly()))
            }

            pinnedConversationProtos.append(pinnedConversationBuilder.buildInfallibly())
        }

        return pinnedConversationProtos
    }
}

// MARK: - Story Distribution List Record

class StorageServiceStoryDistributionListRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = Data
    typealias RecordType = StorageServiceProtoStoryDistributionListRecord

    private let localIdentifiers: LocalIdentifiers

    private let privateStoryThreadDeletionManager: any PrivateStoryThreadDeletionManager
    private let recipientStore: RecipientStore
    private let recipientFetcher: RecipientFetcher
    private let storyRecipientManager: StoryRecipientManager
    private let storyRecipientStore: StoryRecipientStore
    private let threadDeletionManager: any ThreadDeletionManager

    init(
        localIdentifiers: LocalIdentifiers,
        privateStoryThreadDeletionManager: any PrivateStoryThreadDeletionManager,
        recipientStore: RecipientStore,
        recipientFetcher: RecipientFetcher,
        storyRecipientManager: StoryRecipientManager,
        storyRecipientStore: StoryRecipientStore,
        threadDeletionManager: any ThreadDeletionManager,
    ) {
        self.localIdentifiers = localIdentifiers
        self.privateStoryThreadDeletionManager = privateStoryThreadDeletionManager
        self.recipientStore = recipientStore
        self.recipientFetcher = recipientFetcher
        self.storyRecipientManager = storyRecipientManager
        self.storyRecipientStore = storyRecipientStore
        self.threadDeletionManager = threadDeletionManager
    }

    func unknownFields(for record: StorageServiceProtoStoryDistributionListRecord) -> UnknownStorage? { record.unknownFields }

    func buildStorageItem(for record: StorageServiceProtoStoryDistributionListRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .storyDistributionList), storyDistributionList: record)
    }

    func buildRecord(
        for distributionListIdentifier: Data,
        unknownFields: UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> StorageServiceProtoStoryDistributionListRecord? {
        guard let uniqueId = UUID(data: distributionListIdentifier)?.uuidString else {
            owsFailDebug("Invalid distributionListIdentifier.")
            return nil
        }

        var builder = StorageServiceProtoStoryDistributionListRecord.builder()
        builder.setIdentifier(distributionListIdentifier)

        if
            let deletedAtTimestamp = privateStoryThreadDeletionManager.deletedAtTimestamp(
                forDistributionListIdentifier: distributionListIdentifier,
                tx: transaction,
            )
        {
            builder.setDeletedAtTimestamp(deletedAtTimestamp)
        } else if
            let story = TSPrivateStoryThread.fetchPrivateStoryThreadViaCache(
                uniqueId: uniqueId,
                transaction: transaction,
            )
        {
            builder.setName(story.name)
            let recipients = storyRecipientManager.fetchRecipients(forStoryThread: story, tx: transaction)
            let serviceIds = recipients.compactMap { $0.aci ?? $0.pni }
            builder.setRecipientServiceIdsBinary(serviceIds.map(\.serviceIdBinary))
            builder.setAllowsReplies(story.allowsReplies)
            builder.setIsBlockList(story.storyViewMode == .blockList)
        } else {
            return nil
        }

        // Unknown

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }

        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoStoryDistributionListRecord,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<Data> {
        guard let identifier = record.identifier, let uniqueId = UUID(data: identifier) else {
            owsFailDebug("identifier unexpectedly missing for distribution list")
            return .invalid
        }

        let existingStory = TSPrivateStoryThread.fetchPrivateStoryThreadViaCache(
            uniqueId: uniqueId.uuidString,
            transaction: transaction,
        )

        // The story has been deleted on another device, record that
        // and ensure we don't try and put it back.
        guard record.deletedAtTimestamp == 0 else {
            if uniqueId.uuidString == TSPrivateStoryThread.myStoryUniqueId {
                // My Story should never be deleted. If someone put such in
                // Storage Service, ignore and overwrite it.
                return .merged(needsUpdate: true, identifier)
            }

            if let existingStory {
                threadDeletionManager.deleteThreads(
                    [existingStory],
                    sendDeleteForMeSyncMessage: false,
                    updateStorageService: false,
                    localIdentifiers: localIdentifiers,
                    tx: transaction,
                )
            }
            privateStoryThreadDeletionManager.recordDeletedAtTimestamp(
                record.deletedAtTimestamp,
                forDistributionListIdentifier: identifier,
                tx: transaction,
            )
            return .merged(needsUpdate: false, identifier)
        }

        var needsUpdate = false

        let remoteRecipientServiceIds: [ServiceId]
        if !record.recipientServiceIdsBinary.isEmpty {
            remoteRecipientServiceIds = record.recipientServiceIdsBinary.compactMap { try? ServiceId.parseFrom(serviceIdBinary: $0) }
        } else {
            remoteRecipientServiceIds = record.recipientServiceIds.compactMap { try? ServiceId.parseFrom(serviceIdString: $0) }
        }

        let remoteRecipientIds = remoteRecipientServiceIds.map {
            return recipientFetcher.fetchOrCreate(serviceId: $0, tx: transaction).id
        }

        if let story = existingStory {
            // My Story has a hardcoded, localized name that we don't sync
            if !story.isMyStory {
                let localName = story.name
                if let name = record.name, localName != name {
                    story.updateWithName(name, updateStorageService: false, transaction: transaction)
                } else if !record.hasName {
                    needsUpdate = true
                }
            }

            let localAllowsReplies = story.allowsReplies
            if record.allowsReplies != localAllowsReplies {
                story.updateWithAllowsReplies(record.allowsReplies, updateStorageService: false, transaction: transaction)
            }

            let hasChanged: Bool = (
                (story.storyViewMode == .blockList) != record.isBlockList
                    || Set(remoteRecipientIds) != Set(storyRecipientStore.fetchRecipientIds(forStoryThreadId: story.sqliteRowId!, tx: transaction)),
            )

            if hasChanged {
                story.updateWithStoryViewMode(
                    record.isBlockList ? .blockList : .explicit,
                    storyRecipientIds: .setTo(remoteRecipientIds),
                    updateStorageService: false,
                    transaction: transaction,
                )
            }
        } else {
            guard let name = record.name else {
                owsFailDebug("new private story missing required name")
                return .invalid
            }
            let newStory = TSPrivateStoryThread(
                uniqueId: uniqueId.uuidString,
                name: name,
                allowsReplies: record.allowsReplies,
                viewMode: record.isBlockList ? .blockList : .explicit,
            )
            newStory.anyInsert(transaction: transaction)

            storyRecipientManager.setRecipientIds(
                remoteRecipientIds,
                for: newStory,
                shouldUpdateStorageService: false,
                tx: transaction,
            )
        }

        return .merged(needsUpdate: needsUpdate, identifier)
    }
}

// MARK: - Installed Sticker Pack Record

class StorageServiceInstalledStickerPackRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = StickerPackId
    typealias RecordType = StorageServiceProtoInstalledStickerPackRecord

    let stickerManager: StickerManager

    init(stickerManager: StickerManager) {
        self.stickerManager = stickerManager
    }

    func unknownFields(for record: StorageServiceProtoInstalledStickerPackRecord) -> UnknownStorage? {
        record.unknownFields
    }

    func buildStorageItem(for record: StorageServiceProtoInstalledStickerPackRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .installedStickerPack), installedStickerPack: record)
    }

    func buildRecord(
        for stickerPackId: StickerPackId,
        unknownFields: SwiftProtobuf.UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> StorageServiceProtoInstalledStickerPackRecord? {
        guard
            let stickerPackRecord = stickerManager.fetchStickerPack(
                stickerPackId: stickerPackId.packId,
                transaction: transaction,
            )
        else {
            return nil
        }

        var builder = StorageServiceProtoInstalledStickerPackRecord.builder()

        if stickerPackRecord.isInstalled {
            guard
                !stickerPackRecord.packKey.isEmpty
            else {
                return nil
            }
            builder.setPackKey(stickerPackRecord.packKey)
            builder.setPosition(UInt32(clamping: stickerPackRecord.sortOrder))
        } else if stickerPackRecord.uninstalledAt > 0 {
            // If a sticker pack is uninstalled, packKey and position should be unset
            builder.setDeletedAtTimestamp(UInt64(clamping: stickerPackRecord.uninstalledAt))
        } else {
            Logger.warn("Got a local record that is neither installed or uninstalled")
            return nil
        }

        builder.setPackID(stickerPackRecord.packId)

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }
        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoInstalledStickerPackRecord,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<StickerPackId> {
        guard
            let packId = record.packID
        else {
            owsFailDebug("Missing packId")
            return .invalid
        }

        let needsUpdate = stickerManager.mergeInstalledStickerPackFromStorageServiceAndCheckNeedsUpdate(
            packId: packId,
            storageServiceRecord: record,
            tx: transaction,
        )

        let stickerPackId = StickerPackId(packId: packId)

        return .merged(needsUpdate: needsUpdate, stickerPackId)
    }
}

// MARK: - Hidden Sticker Pack Record

class StorageServiceHiddenStickerPackRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = StickerPackId
    typealias RecordType = StorageServiceProtoHiddenStickerPackRecord

    let stickerManager: StickerManager

    init(stickerManager: StickerManager) {
        self.stickerManager = stickerManager
    }

    func unknownFields(for record: StorageServiceProtoHiddenStickerPackRecord) -> UnknownStorage? {
        record.unknownFields
    }

    func buildStorageItem(for record: StorageServiceProtoHiddenStickerPackRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .hiddenStickerPack), hiddenStickerPack: record)
    }

    func buildRecord(
        for stickerPackId: StickerPackId,
        unknownFields: SwiftProtobuf.UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> StorageServiceProtoHiddenStickerPackRecord? {
        guard
            let stickerPackRecord = stickerManager.fetchStickerPack(
                stickerPackId: stickerPackId.packId,
                transaction: transaction,
            )
        else {
            return nil
        }

        var builder = StorageServiceProtoHiddenStickerPackRecord.builder()

        if stickerPackRecord.isHidden {
            guard
                !stickerPackRecord.packKey.isEmpty
            else {
                return nil
            }
            builder.setPackKey(stickerPackRecord.packKey)
        } else if stickerPackRecord.unhiddenAt > 0 {
            // If a sticker pack is unhidden, packKey should be unset
            builder.setUnhiddenAtTimestamp(UInt64(clamping: stickerPackRecord.unhiddenAt))
        } else {
            return nil
        }

        builder.setPackID(stickerPackRecord.packId)

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }
        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoHiddenStickerPackRecord,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<StickerPackId> {
        guard
            let packId = record.packID,
            !packId.isEmpty
        else {
            owsFailDebug("Missing packId")
            return .invalid
        }

        let needsUpdate = stickerManager.mergeHiddenStickerPackFromStorageServiceAndCheckNeedsUpdate(
            packId: packId,
            storageServiceRecord: record,
            tx: transaction,
        )

        let stickerPackId = StickerPackId(packId: packId)

        return .merged(needsUpdate: needsUpdate, stickerPackId)
    }
}

// MARK: - Call Link Record

class StorageServiceCallLinkRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = Data
    typealias RecordType = StorageServiceProtoCallLinkRecord

    let callLinkStore: CallLinkRecordStore
    private let callRecordDeleteManager: any CallRecordDeleteManager
    private let callRecordStore: any CallRecordStore

    init(
        callLinkStore: CallLinkRecordStore,
        callRecordDeleteManager: any CallRecordDeleteManager,
        callRecordStore: any CallRecordStore,
    ) {
        self.callLinkStore = callLinkStore
        self.callRecordDeleteManager = callRecordDeleteManager
        self.callRecordStore = callRecordStore
    }

    func unknownFields(for record: StorageServiceProtoCallLinkRecord) -> UnknownStorage? { record.unknownFields }

    func buildStorageItem(for record: StorageServiceProtoCallLinkRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .callLink), callLink: record)
    }

    func buildRecord(
        for rootKeyData: Data,
        unknownFields: UnknownStorage?,
        transaction tx: DBReadTransaction,
    ) -> StorageServiceProtoCallLinkRecord? {
        guard let rootKey = try? CallLinkRootKey(rootKeyData) else {
            owsFailDebug("Invalid CallLinkRootKey")
            return nil
        }
        let roomId = rootKey.deriveRoomId()
        let callLink = self.callLinkStore.fetch(roomId: roomId, tx: tx)

        guard let callLink, callLink.adminPasskey != nil || callLink.adminDeletedAtTimestampMs != nil else {
            // We're not an admin, so this link doesn't go in Storage Service.
            return nil
        }

        var builder = StorageServiceProtoCallLinkRecord.builder()
        builder.setRootKey(rootKey.bytes)
        if let adminDeletedAtTimestampMs = callLink.adminDeletedAtTimestampMs {
            builder.setDeletedAtTimestampMs(adminDeletedAtTimestampMs)
        } else if let adminPasskey = callLink.adminPasskey {
            builder.setAdminPasskey(adminPasskey)
        }

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }
        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoCallLinkRecord,
        transaction tx: DBWriteTransaction,
    ) -> StorageServiceMergeResult<Data> {
        guard let rootKeyData = record.rootKey, let rootKey = try? CallLinkRootKey(rootKeyData) else {
            owsFailDebug("invalid rootKey")
            return .invalid
        }
        var (callLink, _) = self.callLinkStore.fetchOrInsert(rootKey: rootKey, tx: tx)
        // The earliest deletion timestamp takes precendence when merging.
        if record.deletedAtTimestampMs > 0 || callLink.adminDeletedAtTimestampMs != nil {
            self.callRecordDeleteManager.deleteCallRecords(
                self.callRecordStore.fetchExisting(conversationId: .callLink(callLinkRowId: callLink.id), limit: nil, tx: tx),
                sendSyncMessageOnDelete: false,
                tx: tx,
            )
            callLink.markDeleted(atTimestampMs: [record.deletedAtTimestampMs, callLink.adminDeletedAtTimestampMs].compacted().min()!)
        } else if let adminPasskey = record.adminPasskey?.nilIfEmpty {
            callLink.adminPasskey = adminPasskey
            callLink.setNeedsFetch()
        }
        self.callLinkStore.update(callLink, tx: tx)
        return .merged(needsUpdate: false, rootKey.bytes)
    }
}

// MARK: - Chat Folder Record

class StorageServiceChatFolderRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = UUID
    typealias RecordType = StorageServiceProtoChatFolderRecord

    let chatFolderStore: ChatFolderStore
    private let groupStore = GroupStore()
    private let recipientStore: RecipientStore
    private let recipientFetcher: RecipientFetcher

    init(
        chatFolderStore: ChatFolderStore,
        recipientStore: RecipientStore,
        recipientFetcher: RecipientFetcher,
    ) {
        self.chatFolderStore = chatFolderStore
        self.recipientStore = recipientStore
        self.recipientFetcher = recipientFetcher
    }

    func unknownFields(for record: StorageServiceProtoChatFolderRecord) -> UnknownStorage? { record.unknownFields }

    func buildStorageItem(for record: StorageServiceProtoChatFolderRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .chatFolder), chatFolder: record)
    }

    // MARK: - Building

    func buildRecord(
        for chatFolderId: UUID,
        unknownFields: UnknownStorage?,
        transaction tx: DBReadTransaction,
    ) -> StorageServiceProtoChatFolderRecord? {
        guard let folder = chatFolderStore.fetchRecord(chatFolderId: chatFolderId, tx: tx) else {
            return nil
        }

        var builder = StorageServiceProtoChatFolderRecord.builder()
        builder.setId(chatFolderId.data)
        builder.setName(folder.name)
        builder.setPosition(folder.position)
        builder.setShowOnlyUnread(folder.showOnlyUnread)
        builder.setShowMutedChats(folder.showMutedChats)
        builder.setIncludeAllIndividualChats(folder.includeAllIndividualChats)
        builder.setIncludeAllGroupChats(folder.includeAllGroupChats)
        switch folder.folderType {
        case .all: builder.setFolderType(.all)
        case .custom: builder.setFolderType(.custom)
        }
        if folder.isDeleted {
            builder.setDeletedAtTimestampMs(UInt64(clamping: folder.deletedAtTimestampMs))
        } else {
            var included = [StorageServiceProtoRecipient]()
            var excluded = [StorageServiceProtoRecipient]()
            for (membershipType, recipient) in recipientProtos(folderRowId: folder.id, tx: tx) {
                switch membershipType {
                case .included: included.append(recipient)
                case .excluded: excluded.append(recipient)
                }
            }
            builder.setIncludedRecipients(included)
            builder.setExcludedRecipients(excluded)
        }
        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }
        return builder.buildInfallibly()
    }

    private func recipientProtos(
        folderRowId: Int64,
        tx: DBReadTransaction,
    ) -> [(ChatFolder.MembershipType, StorageServiceProtoRecipient)] {
        let memberships = chatFolderStore.fetchMemberships(folderRowId: folderRowId, tx: tx)
        return memberships.compactMap { membership in
            let identifier: StorageServiceProtoRecipientOneOfIdentifier
            switch membership.chat {
            case .contact(let recipientRowId):
                guard let contactProto = contactProto(recipientRowId: recipientRowId, tx: tx) else {
                    return nil
                }
                identifier = .contact(contactProto)
            case .group(let groupRowId):
                guard let masterKey = groupStore.fetchGroup(rowId: groupRowId, tx: tx)?.masterKey else {
                    return nil
                }
                identifier = .groupMasterKey(masterKey.serialize())
            }
            var builder = StorageServiceProtoRecipient.builder()
            builder.setIdentifier(identifier)
            return (membership.membershipType, builder.buildInfallibly())
        }
    }

    private func contactProto(
        recipientRowId: SignalRecipient.RowId,
        tx: DBReadTransaction,
    ) -> StorageServiceProtoRecipientContact? {
        guard
            let recipient = recipientStore.fetchRecipient(rowId: recipientRowId, tx: tx),
            let address = NormalizedDatabaseRecordAddress(
                aci: recipient.aci,
                phoneNumber: recipient.phoneNumber?.stringValue,
                pni: recipient.pni,
            ),
            let serviceId = address.serviceId
        else {
            return nil
        }
        var builder = StorageServiceProtoRecipientContact.builder()
        builder.setServiceIDBinary(serviceId.serviceIdBinary)
        if let phoneNumber = address.phoneNumber {
            builder.setE164(phoneNumber)
        }
        return builder.buildInfallibly()
    }

    // MARK: - Merging

    func mergeRecord(
        _ record: StorageServiceProtoChatFolderRecord,
        transaction tx: DBWriteTransaction,
    ) -> StorageServiceMergeResult<UUID> {
        guard
            let id = record.id,
            let (uuid, byteCount) = UUID.from(data: id),
            byteCount == id.count
        else {
            return .invalid
        }

        let folderType: ChatFolderRecord.FolderType
        switch record.folderType {
        case .all: folderType = .all
        case .custom: folderType = .custom
        case .unknown, .UNRECOGNIZED: return .invalid
        }

        let deletedAtTimestampMs = Int64(clamping: record.deletedAtTimestampMs)

        var localRecord = chatFolderStore.fetchRecord(chatFolderId: uuid, tx: tx)
        var replacedId: UUID?
        if localRecord == nil, folderType == .all {
            // localRecord is nil, meaning we don't have a local record
            // _with this ID_, but we should still already have a .all folder
            // _with a different ID_.
            replacedId = chatFolderStore.fetchOrInsertAllChatsRecord(tx: tx).chatFolderId
            chatFolderStore.setAllChatsChatFolderId(uuid, tx: tx)
            localRecord = chatFolderStore.fetchRecord(chatFolderId: uuid, tx: tx)
        }

        let isDeleted = deletedAtTimestampMs > 0

        if folderType == .all, isDeleted {
            // All Chats shouldn't ever be deleted, so fix it if it happened.
            return .merged(needsUpdate: true, uuid, replacedId: replacedId)
        }

        if let localRecord, localRecord.isDeleted {
            // Earliest deletion wins. If the local record is deleted but it
            // isn't deleted remotely, push that.
            let needsUpdate = !isDeleted || deletedAtTimestampMs > localRecord.deletedAtTimestampMs
            if isDeleted, deletedAtTimestampMs < localRecord.deletedAtTimestampMs {
                chatFolderStore.markDeleted(
                    chatFolderId: uuid,
                    deletedAtTimestampMs: deletedAtTimestampMs,
                    tx: tx,
                )
            }
            return .merged(needsUpdate: needsUpdate, uuid, replacedId: replacedId)
        }

        if isDeleted {
            if let localRecord {
                chatFolderStore.markDeleted(
                    chatFolderId: localRecord.chatFolderId,
                    deletedAtTimestampMs: deletedAtTimestampMs,
                    tx: tx,
                )
            } else {
                _ = chatFolderStore.insertCustomFolderRecord(
                    chatFolderId: uuid,
                    name: record.name ?? "",
                    position: ChatFolderRecord.deletedPosition,
                    showOnlyUnread: record.showOnlyUnread,
                    showMutedChats: record.showMutedChats,
                    includeAllIndividualChats: record.includeAllIndividualChats,
                    includeAllGroupChats: record.includeAllGroupChats,
                    deletedAtTimestampMs: deletedAtTimestampMs,
                    tx: tx,
                )
            }
            return .merged(needsUpdate: false, uuid, replacedId: replacedId)
        }

        let updated: ChatFolderRecord
        if var localRecord {
            localRecord.name = record.name ?? ""
            localRecord.showOnlyUnread = record.showOnlyUnread
            localRecord.showMutedChats = record.showMutedChats
            localRecord.includeAllIndividualChats = record.includeAllIndividualChats
            localRecord.includeAllGroupChats = record.includeAllGroupChats
            localRecord.position = record.position
            chatFolderStore.update(localRecord, tx: tx)
            updated = localRecord
        } else {
            // All Chats always has a local record by now, so this is a new
            // custom folder.
            updated = chatFolderStore.insertCustomFolderRecord(
                chatFolderId: uuid,
                name: record.name ?? "",
                position: record.position,
                showOnlyUnread: record.showOnlyUnread,
                showMutedChats: record.showMutedChats,
                includeAllIndividualChats: record.includeAllIndividualChats,
                includeAllGroupChats: record.includeAllGroupChats,
                deletedAtTimestampMs: 0,
                tx: tx,
            )
        }

        chatFolderStore.replaceMemberships(
            folderRowId: updated.id,
            includedChats: chats(record.includedRecipients, tx: tx),
            excludedChats: chats(record.excludedRecipients, tx: tx),
            tx: tx,
        )

        return .merged(needsUpdate: false, uuid, replacedId: replacedId)
    }

    /// Chats are members through their SignalRecipient or GroupRecord, which
    /// are created if needed, so they're kept even if their thread doesn't
    /// exist yet.
    private func chats(
        _ recipients: [StorageServiceProtoRecipient],
        tx: DBWriteTransaction,
    ) -> Set<ChatFolderChatRecord.Chat> {
        var chats = Set<ChatFolderChatRecord.Chat>()
        for recipient in recipients {
            switch recipient.identifier {
            case .contact(let contact)?:
                let serviceId = ServiceId.parseFrom(
                    serviceIdBinary: contact.serviceIDBinary,
                    serviceIdString: contact.serviceID,
                )
                // Prefer the ACI or PNI. A contact found by phone number alone
                // has no service ID, so building the folder would leave it out.
                // The record's phone number isn't trusted to link a PNI to it.
                let signalRecipient: SignalRecipient
                if let serviceId {
                    signalRecipient = recipientFetcher.fetchOrCreate(serviceId: serviceId, tx: tx)
                } else if let phoneNumber = E164(contact.e164) {
                    signalRecipient = recipientFetcher.fetchOrCreate(phoneNumber: phoneNumber, tx: tx)
                } else {
                    Logger.warn("Dropping chat folder member with an invalid address")
                    continue
                }
                chats.insert(.contact(recipientRowId: signalRecipient.id))
            case .groupMasterKey(let masterKeyData)?:
                guard let masterKey = try? GroupMasterKey(contents: masterKeyData) else {
                    Logger.warn("Dropping chat folder group with an invalid master key")
                    continue
                }
                let secretParams = GroupV2ContextInfo.deriveFrom(masterKey: masterKey).groupSecretParams
                let groupRecord = groupStore.fetchGroupOrInsert(
                    secretParams: secretParams,
                    tx: tx,
                )
                chats.insert(.group(groupRowId: groupRecord.rowId))
            case .legacyGroupID?:
                // Legacy chats only appear in All chats, so a GV1 group from
                // another client isn't kept. Editing the folder here uploads
                // it without the group.
                continue
            case nil:
                continue
            }
        }
        return chats
    }
}

class StorageServiceFavoriteStickerRecordUpdater: StorageServiceRecordUpdater {
    typealias IdType = FavoriteStickerId
    typealias RecordType = StorageServiceProtoFavoriteStickerRecord

    let stickerManager: StickerManager

    init(
        stickerManager: StickerManager,
    ) {
        self.stickerManager = stickerManager
    }

    func unknownFields(for record: StorageServiceProtoFavoriteStickerRecord) -> UnknownStorage? {
        record.unknownFields
    }

    func buildStorageItem(for record: StorageServiceProtoFavoriteStickerRecord) -> StorageService.StorageItem {
        return StorageService.StorageItem(identifier: .generate(type: .favoriteStickerPack), favoriteSticker: record)
    }

    func buildRecord(
        for favoriteStickerId: FavoriteStickerId,
        unknownFields: SwiftProtobuf.UnknownStorage?,
        transaction: DBReadTransaction,
    ) -> StorageServiceProtoFavoriteStickerRecord? {
        guard
            let favoriteStickerRecord = stickerManager.fetchFavoriteStickerRecord(
                packId: favoriteStickerId.packId,
                stickerId: favoriteStickerId.stickerId,
                tx: transaction,
            )
        else {
            return nil
        }

        var builder = StorageServiceProtoFavoriteStickerRecord.builder()

        // If a sticker is unfavorited, packKey and favoritedAt should be unset
        if let unfavoritedAt = favoriteStickerRecord.unfavoritedAt {
            builder.setDeletedAtTimestamp(UInt64(clamping: unfavoritedAt))
        } else {
            guard
                let favoritedAt = favoriteStickerRecord.favoritedAt,
                let packKey = favoriteStickerRecord.packKey
            else {
                return nil
            }
            builder.setPackKey(packKey)
            builder.setFavoritedAtTimestamp(UInt64(clamping: favoritedAt))
        }

        builder.setPackID(favoriteStickerRecord.packId)
        builder.setStickerID(favoriteStickerRecord.stickerId)

        if let unknownFields {
            builder.setUnknownFields(unknownFields)
        }
        return builder.buildInfallibly()
    }

    func mergeRecord(
        _ record: StorageServiceProtoFavoriteStickerRecord,
        transaction: DBWriteTransaction,
    ) -> StorageServiceMergeResult<FavoriteStickerId> {
        guard
            let packID = record.packID
        else {
            owsFailDebug("invalid sticker pack info")
            return .invalid
        }

        let needsUpdate = stickerManager.mergeFavoriteStickerFromStorageServiceAndCheckNeedsUpdate(
            packID: packID,
            storageServiceRecord: record,
            tx: transaction,
        )

        let favoriteStickerId = FavoriteStickerId(packId: packID, stickerId: record.stickerID)

        return .merged(needsUpdate: needsUpdate, favoriteStickerId)
    }
}

// MARK: -

extension StorageServiceProtoOptionalBool {
    var boolValue: Bool? {
        switch self {
        case .unset: return nil
        case .true: return true
        case .false: return false
        case .UNRECOGNIZED: return nil
        }
    }

    var isUnrecognized: Bool {
        if case .UNRECOGNIZED = self { true } else { false }
    }

    init(_ boolValue: Bool?) {
        switch boolValue {
        case nil: self = .unset
        case true: self = .true
        case false: self = .false
        }
    }
}

private extension QRCodeColor {
    var asProto: StorageServiceProtoAccountRecordUsernameLinkColor {
        switch self {
        case .blue: return .blue
        case .white: return .white
        case .grey: return .grey
        case .olive: return .olive
        case .green: return .green
        case .orange: return .orange
        case .pink: return .pink
        case .purple: return .purple
        }
    }

    init(proto: StorageServiceProtoAccountRecordUsernameLinkColor) {
        switch proto {
        case .blue: self = .blue
        case .white: self = .white
        case .grey: self = .grey
        case .olive: self = .olive
        case .green: self = .green
        case .orange: self = .orange
        case .pink: self = .pink
        case .purple: self = .purple
        case .unknown, .UNRECOGNIZED:
            Logger.warn("Unrecognized username link color in proto!")
            self = .unknown
        }
    }
}
