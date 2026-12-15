//
// Copyright 2017 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import CryptoKit
import Foundation
public import LibSignalClient

public enum ProfileRequestError: Error {
    case notAuthorized
    case notFound
    case rateLimit
}

// MARK: -

public class ProfileFetcherJob {
    private let serviceId: ServiceId
    private let groupIdContext: GroupIdentifier?
    private let mustFetchNewCredential: Bool
    private let skipEtag: Bool
    private let authedAccount: AuthedAccount

    private let accountChecker: AccountChecker
    private let db: any DB
    private let disappearingMessagesConfigurationStore: any DisappearingMessagesConfigurationStore
    private let groupSendEndorsementStore: GroupSendEndorsementStore
    private let identityManager: any OWSIdentityManager
    private let localProfileChecker: LocalProfileChecker
    private let paymentsHelper: any PaymentsHelper
    private let localProfileDataHashStore = LocalProfileDataHashStore()
    private let profileEtagStore: ProfileEtagStore
    private let profileManager: any ProfileManager
    private let profileV2Fetcher: ProfileV2Fetcher
    private let recipientCapabilityStore: RecipientCapabilityStore
    private let recipientStore: RecipientStore
    private let recipientFetcher: RecipientFetcher
    private let remoteConfigProvider: any RemoteConfigProvider
    private let syncManager: any SyncManager
    private let threadStore: any ThreadStore
    private let tsAccountManager: any TSAccountManager
    private let udManager: any OWSUDManager
    private let versionedProfiles: any VersionedProfiles
    private let userProfileWriter: UserProfileWriter

    init(
        serviceId: ServiceId,
        groupIdContext: GroupIdentifier?,
        mustFetchNewCredential: Bool,
        skipEtag: Bool,
        authedAccount: AuthedAccount,
        accountChecker: AccountChecker,
        db: any DB,
        disappearingMessagesConfigurationStore: any DisappearingMessagesConfigurationStore,
        groupSendEndorsementStore: GroupSendEndorsementStore,
        identityManager: any OWSIdentityManager,
        localProfileChecker: LocalProfileChecker,
        paymentsHelper: any PaymentsHelper,
        profileEtagStore: ProfileEtagStore,
        profileManager: any ProfileManager,
        profileV2Fetcher: ProfileV2Fetcher,
        recipientCapabilityStore: RecipientCapabilityStore,
        recipientStore: RecipientStore,
        recipientFetcher: RecipientFetcher,
        remoteConfigProvider: any RemoteConfigProvider,
        syncManager: any SyncManager,
        threadStore: any ThreadStore,
        tsAccountManager: any TSAccountManager,
        udManager: any OWSUDManager,
        versionedProfiles: any VersionedProfiles,
        userProfileWriter: UserProfileWriter,
    ) {
        self.serviceId = serviceId
        self.groupIdContext = groupIdContext
        self.mustFetchNewCredential = mustFetchNewCredential
        self.skipEtag = skipEtag
        self.authedAccount = authedAccount
        self.accountChecker = accountChecker
        self.db = db
        self.disappearingMessagesConfigurationStore = disappearingMessagesConfigurationStore
        self.groupSendEndorsementStore = groupSendEndorsementStore
        self.identityManager = identityManager
        self.localProfileChecker = localProfileChecker
        self.paymentsHelper = paymentsHelper
        self.profileEtagStore = profileEtagStore
        self.profileManager = profileManager
        self.profileV2Fetcher = profileV2Fetcher
        self.recipientCapabilityStore = recipientCapabilityStore
        self.recipientStore = recipientStore
        self.recipientFetcher = recipientFetcher
        self.remoteConfigProvider = remoteConfigProvider
        self.syncManager = syncManager
        self.threadStore = threadStore
        self.tsAccountManager = tsAccountManager
        self.udManager = udManager
        self.versionedProfiles = versionedProfiles
        self.userProfileWriter = userProfileWriter
    }

    // MARK: -

    public func run() async throws -> ProfileFetchResult {
        let backgroundTask = addBackgroundTask()
        defer {
            backgroundTask.end()
        }

        let localIdentifiers = try tsAccountManager.localIdentifiersWithMaybeSneakyTransaction(authedAccount: authedAccount)
        do {
            let fetchedProfile = try await requestProfile(localIdentifiers: localIdentifiers)
            await updateProfile(
                fetchedProfile: fetchedProfile,
                localIdentifiers: localIdentifiers,
                userProfileWriter: userProfileWriter,
            )
            return fetchedProfile
        } catch ProfileRequestError.notFound {
            let isRegistered = db.read { tx in
                return recipientStore.fetchRecipient(serviceId: serviceId, transaction: tx)?.isRegistered == true
            }
            if isRegistered {
                _ = try? await accountChecker.checkIfAccountExists(serviceId: serviceId, localIdentifiers: localIdentifiers)
            }
            throw ProfileRequestError.notFound
        }
    }

    private func requestProfile(localIdentifiers: LocalIdentifiers) async throws -> ProfileFetchResult {
        do {
            return try await Retry.performWithBackoff(maxAttempts: 3) {
                return try await requestProfileAttempt(localIdentifiers: localIdentifiers)
            }
        } catch where error.httpStatusCode == 401 {
            throw ProfileRequestError.notAuthorized
        } catch where error.httpStatusCode == 404 {
            throw ProfileRequestError.notFound
        } catch where error.httpStatusCode == 429 {
            throw ProfileRequestError.rateLimit
        } catch SignalError.rateLimitedError {
            throw ProfileRequestError.rateLimit
        }
    }

    private func requestProfileAttempt(localIdentifiers: LocalIdentifiers) async throws -> ProfileFetchResult {
        let serviceId = self.serviceId
        let versionedProfiles = self.versionedProfiles

        let versionedFetchParameters = try db.read { tx in
            return try self.readVersionedFetchParameters(localIdentifiers: localIdentifiers, tx: tx)
        }
        if
            let versionedFetchParameters,
            remoteConfigProvider.currentConfig().profilesV2Enabled
        {
            if let fetchedProfile = try await requestVersionedProfileV2(versionedFetchParameters) {
                return fetchedProfile
            }
        } else if let versionedFetchParameters {
            let versionedProfileRequest = try versionedProfiles.versionedProfileRequest(
                for: versionedFetchParameters.target.aci,
                profileKey: versionedFetchParameters.profileKey,
                shouldRequestCredential: versionedFetchParameters.shouldRequestCredential,
                udAccessKey: versionedFetchParameters.target.udAccess?.key,
                auth: self.authedAccount.chatServiceAuth,
            )
            do {
                let response = try await makeRequest(versionedProfileRequest.request)
                guard let params = response.responseBodyParamParser else {
                    throw OWSAssertionError("Missing or invalid JSON!")
                }
                let profile = try SignalServiceProfile.fromResponse(
                    serviceId: serviceId,
                    params: params,
                )

                await versionedProfiles.didFetchProfile(profile: profile, profileRequest: versionedProfileRequest)

                return ProfileFetchResult(profile: profile, profileKey: versionedProfileRequest.profileKey, avatarCdn: .cdn0)
            } catch where versionedFetchParameters.target.udAccess != nil && error.httpStatusCode == 401 {
                // Fall back to an unversioned fetch...
            }
        }

        if self.mustFetchNewCredential {
            throw ProfileFetcherError.couldNotFetchCredential
        }

        // If we can't fetch a versioned profile, or if we run into an auth error
        // when using an access key, fall back to an unversioned profile fetch.

        let endorsement = { () -> GroupSendFullTokenBuilder? in
            guard let groupId = self.groupIdContext else {
                return nil
            }
            do {
                return try db.read { tx in try readGroupSendEndorsement(groupId: groupId, tx: tx) }
            } catch {
                owsFailDebug("Couldn't fetch GSE for profile fetch: \(error)")
                return nil
            }
        }()

        let requestMaker = RequestMaker(
            label: "Profile Fetch",
            serviceId: serviceId,
            canUseStoryAuth: false,
            accessKey: nil,
            endorsement: endorsement,
            authedAccount: self.authedAccount,
            options: [.allowIdentifiedFallback, .isProfileFetch],
        )

        let result = try await requestMaker.makeRequest { sealedSenderAuth in
            return OWSRequestFactory.getUnversionedProfileRequest(
                serviceId: serviceId,
                auth: sealedSenderAuth.map({ .sealedSender($0) }) ?? .identified(self.authedAccount.chatServiceAuth),
            )
        }

        guard let params = result.response.responseBodyParamParser else {
            throw OWSAssertionError("Missing or invalid JSON!")
        }
        let profile = try SignalServiceProfile.fromResponse(
            serviceId: serviceId,
            params: params,
        )

        return ProfileFetchResult(profile: profile, profileKey: nil, avatarCdn: .cdn0)
    }

    /// Returns nil if the caller should fall back to an unversioned fetch.
    private func requestVersionedProfileV2(
        _ parameters: VersionedFetchParameters,
    ) async throws -> ProfileFetchResult? {
        let aci = parameters.target.aci
        let profileKey = parameters.profileKey
        let fetchedProfile: ProfileFetchResult
        do {
            switch parameters.target {
            case .localUser:
                let localProfile = try await profileV2Fetcher.fetchLocalProfile(aci: aci, profileKey: profileKey)
                fetchedProfile = ProfileFetchResult(
                    aci: aci,
                    profileKey: profileKey,
                    fetchedProfile: localProfile.fetchedProfile,
                    entitlementBadges: localProfile.badges,
                    capabilities: localProfile.capabilities,
                )
            case .otherUser(_, let udAccess):
                let otherProfile = try await profileV2Fetcher.fetchProfile(
                    aci: aci,
                    profileKey: profileKey,
                    accessKey: udAccess.key.keyData,
                    etag: parameters.etag,
                )
                switch otherProfile.profile {
                case .unchanged:
                    fetchedProfile = ProfileFetchResult(unchangedProfileFor: aci, capabilities: otherProfile.capabilities)
                case .fetched(let otherFetchedProfile):
                    fetchedProfile = ProfileFetchResult(
                        aci: aci,
                        profileKey: profileKey,
                        fetchedProfile: otherFetchedProfile,
                        entitlementBadges: nil,
                        capabilities: otherProfile.capabilities,
                    )
                }
            }
        } catch SignalError.requestUnauthorized where !parameters.target.isLocalUser {
            // Our access key for them is probably out of date or their account no longer
            // exists. An unversioned fetch figures this out and will cause us to no longer
            // use the stale key.
            return nil
        } catch SignalError.profileNotFound, SignalError.profileCantBeDecoded {
            // There's no usable profile for this key, but an unversioned fetch still
            // updates their identity key and capabilities.
            return nil
        }

        if parameters.shouldRequestCredential {
            do {
                let credential = try await profileV2Fetcher.fetchProfileKeyCredential(aci: aci, profileKey: profileKey)
                try await versionedProfiles.didFetchProfileKeyCredential(credential: credential, aci: aci, profileKey: profileKey)
            } catch {
                Logger.warn("Couldn't fetch profile key credential: \(error)")
                if mustFetchNewCredential {
                    switch error {
                    case SignalError.requestUnauthorized, SignalError.profileNotFound:
                        throw ProfileFetcherError.couldNotFetchCredential
                    default:
                        // Rethrow other errors (like network errors)
                        throw error
                    }
                }
            }
        }

        return fetchedProfile
    }

    enum VersionedFetchTarget {
        case localUser(Aci)
        case otherUser(Aci, OWSUDAccess)

        var aci: Aci {
            switch self {
            case .localUser(let aci), .otherUser(let aci, _): aci
            }
        }

        var udAccess: OWSUDAccess? {
            switch self {
            case .localUser: nil
            case .otherUser(_, let udAccess): udAccess
            }
        }

        var isLocalUser: Bool {
            switch self {
            case .localUser: true
            case .otherUser: false
            }
        }
    }

    private struct VersionedFetchParameters {
        var target: VersionedFetchTarget
        var profileKey: ProfileKey
        var shouldRequestCredential: Bool
        var etag: ProfileEtag?
    }

    private func readVersionedFetchParameters(
        localIdentifiers: LocalIdentifiers,
        tx: DBReadTransaction,
    ) throws -> VersionedFetchParameters? {
        let _versionedFetchParameters = Self._readVersionedFetchParameters(
            serviceId: self.serviceId,
            localIdentifiers: localIdentifiers,
            profileManager: self.profileManager,
            udManager: self.udManager,
            tx: tx,
        )
        guard let _versionedFetchParameters else {
            return nil
        }
        return VersionedFetchParameters(
            target: _versionedFetchParameters.target,
            profileKey: _versionedFetchParameters.profileKey,
            shouldRequestCredential: try (
                self.mustFetchNewCredential
                    || self.versionedProfiles.validProfileKeyCredential(for: _versionedFetchParameters.target.aci, transaction: tx) == nil
            ),
            etag: Self.etagToSend(
                target: _versionedFetchParameters.target,
                profileKey: _versionedFetchParameters.profileKey,
                skipEtag: skipEtag,
                recipientStore: recipientStore,
                profileEtagStore: profileEtagStore,
                tx: tx,
            ),
        )
    }

    static func etagToSend(
        target: VersionedFetchTarget,
        profileKey: ProfileKey,
        skipEtag: Bool,
        recipientStore: RecipientStore,
        profileEtagStore: ProfileEtagStore,
        tx: DBReadTransaction,
    ) -> ProfileEtag? {
        if skipEtag {
            return nil
        }
        switch target {
        case .localUser:
            return nil
        case .otherUser(let aci, let udAccess):
            switch udAccess.mode {
            case .unknown:
                // We need a full response to learn their access mode. Don't send an etag to
                // ensure we get one.
                return nil
            case .enabled, .unrestricted:
                return recipientStore.fetchRecipient(serviceId: aci, transaction: tx).flatMap {
                    profileEtagStore.etag(recipientId: $0.id, profileKey: profileKey, tx: tx)
                }
            }
        }
    }

    private struct _VersionedFetchParameters {
        var target: VersionedFetchTarget
        var profileKey: ProfileKey
    }

    private static func _readVersionedFetchParameters(
        serviceId: ServiceId,
        localIdentifiers: LocalIdentifiers,
        profileManager: any ProfileManager,
        udManager: any OWSUDManager,
        tx: DBReadTransaction,
    ) -> _VersionedFetchParameters? {
        switch serviceId.concreteType {
        case .pni:
            return nil
        case .aci(let aci):
            let profileKey = profileManager.userProfile(
                for: SignalServiceAddress(aci),
                tx: tx,
            )?.profileKey
            guard let profileKey else {
                return nil
            }
            let target: VersionedFetchTarget
            if localIdentifiers.aci == aci {
                // Don't use UD for "self" profile fetches.
                target = .localUser(aci)
            } else if let udAccess = udManager.udAccess(for: aci, tx: tx) {
                target = .otherUser(aci, udAccess)
            } else {
                // We probably have the wrong profile key. Fall back to an unversioned
                // fetch; that'll allow us to check if we know the profile key or not.
                return nil
            }

            return _VersionedFetchParameters(
                target: target,
                profileKey: ProfileKey(profileKey),
            )
        }
    }

    public static func canTryToFetchCredential(
        serviceId: ServiceId,
        localIdentifiers: LocalIdentifiers,
        profileManager: any ProfileManager,
        udManager: any OWSUDManager,
        tx: DBReadTransaction,
    ) -> Bool {
        return _readVersionedFetchParameters(
            serviceId: serviceId,
            localIdentifiers: localIdentifiers,
            profileManager: profileManager,
            udManager: udManager,
            tx: tx,
        ) != nil
    }

    private func readGroupSendEndorsement(groupId: GroupIdentifier, tx: DBReadTransaction) throws -> GroupSendFullTokenBuilder? {
        guard let aci = serviceId as? Aci else {
            return nil
        }
        guard let groupRecord = GroupStore().fetchGroup(forGroupId: groupId, tx: tx) else {
            throw OWSGenericError("missing group")
        }
        guard let secretParams = groupRecord.deriveSecretParams() else {
            throw OWSGenericError("missing secret params")
        }
        let combinedEndorsement = groupSendEndorsementStore.fetchCombinedEndorsement(groupRowId: groupRecord.rowId, tx: tx)
        guard let combinedEndorsement else {
            // Perhaps we haven't fetched it or it expired.
            return nil
        }
        guard
            let recipient = recipientStore.fetchRecipient(serviceId: aci, transaction: tx),
            let individualEndorsement = groupSendEndorsementStore.fetchIndividualEndorsement(
                groupRowId: groupRecord.rowId,
                recipientId: recipient.id,
                tx: tx,
            )
        else {
            throw OWSAssertionError("Can't find GSE for group member that should have one.")
        }
        return GroupSendFullTokenBuilder(
            secretParams: secretParams,
            expiration: combinedEndorsement.expiration,
            endorsement: try GroupSendEndorsement(contents: individualEndorsement.endorsement),
        )
    }

    private func makeRequest(_ request: TSRequest) async throws -> HTTPResponse {
        let networkManager = SSKEnvironment.shared.networkManagerRef
        return try await networkManager.asyncRequest(request)
    }

    private func updateProfile(
        fetchedProfile: ProfileFetchResult,
        localIdentifiers: LocalIdentifiers,
        userProfileWriter: UserProfileWriter,
    ) async {
        let avatarDownloadResult = await downloadAvatarIfNeeded(
            serviceId: fetchedProfile.serviceId,
            profile: fetchedProfile.profile,
            localIdentifiers: localIdentifiers,
        )

        await updateProfile(
            fetchedProfile: fetchedProfile,
            avatarDownloadResult: avatarDownloadResult,
            localIdentifiers: localIdentifiers,
            userProfileWriter: userProfileWriter,
        )
    }

    private struct AvatarDownloadResult {
        var avatarUrl: OptionalChange<CdnUrl?>
        var localFileUrl: OptionalChange<URL?>
    }

    private func downloadAvatarIfNeeded(
        serviceId: ServiceId,
        profile: ProfileFetchResult.Profile,
        localIdentifiers: LocalIdentifiers,
    ) async -> AvatarDownloadResult {
        if localIdentifiers.contains(serviceId: serviceId) {
            // Profile fetches NEVER touch the local user's avatar.
            return AvatarDownloadResult(avatarUrl: .noChange, localFileUrl: .noChange)
        }
        let profileAddress = SignalServiceAddress(serviceId)
        let storedUserProfile = db.read { tx in
            return profileManager.userProfile(for: profileAddress, tx: tx)
        }
        let newAvatarUrl: CdnUrl
        let profileKey: ProfileKey
        switch profile {
        case .unchanged:
            // The profile hasn't changed, so download the stored avatar if we don't have it yet.
            guard let storedAvatarUrl = storedUserProfile?.avatarUrl, let storedProfileKey = storedUserProfile?.profileKey else {
                return AvatarDownloadResult(avatarUrl: .noChange, localFileUrl: .noChange)
            }
            newAvatarUrl = storedAvatarUrl
            profileKey = ProfileKey(storedProfileKey)
        case .fetched(let contents):
            guard let fetchedProfileKey = contents.profileKey, contents.decryptedProfile != nil else {
                // If we don't have a profile key for this user, or if the rest of their
                // encrypted profile wasn't valid, don't change their avatar because we
                // aren't changing their name.
                return AvatarDownloadResult(avatarUrl: .noChange, localFileUrl: .noChange)
            }
            guard let fetchedAvatarUrl = contents.avatarUrl else {
                // If profile has no avatar, we don't need to download the avatar.
                return AvatarDownloadResult(avatarUrl: .setTo(nil), localFileUrl: .setTo(nil))
            }
            newAvatarUrl = fetchedAvatarUrl
            profileKey = fetchedProfileKey
        }

        if let storedUserProfile, storedUserProfile.avatarUrl == newAvatarUrl, storedUserProfile.hasAvatarData() {
            return AvatarDownloadResult(avatarUrl: .noChange, localFileUrl: .noChange)
        }

        let shouldPreventDownload = db.read { tx -> Bool in
            SSKEnvironment.shared.contactManagerImplRef.shouldBlockAvatarDownload(
                address: profileAddress,
                tx: tx,
            )
        }

        if shouldPreventDownload {
            return AvatarDownloadResult(avatarUrl: .setTo(newAvatarUrl), localFileUrl: .setTo(nil))
        }

        let temporaryAvatarUrl: URL?
        do {
            temporaryAvatarUrl = try await profileManager.downloadAndDecryptAvatar(
                avatarUrl: newAvatarUrl,
                profileKey: profileKey,
            )
        } catch {
            // Log only domain/code; the raw error's userInfo can contain the
            // avatar CDN URL.
            Logger.warn("Error: \(error.shortDescription)")

            // Reaching this point with anything other than a network failure or
            // timeout should be very rare. It might reflect:
            //
            // * A race around rotating profile keys which would cause a decryption
            //   error.
            //
            // * An incomplete profile update (profile updated but avatar not uploaded
            //   afterward). This might be due to a race with an update that is in
            //   flight. We should eventually recover since profile updates are
            //   durable.
            temporaryAvatarUrl = nil
        }
        return AvatarDownloadResult(
            avatarUrl: .setTo(newAvatarUrl),
            localFileUrl: .setTo(temporaryAvatarUrl),
        )
    }

    private func updateProfile(
        fetchedProfile: ProfileFetchResult,
        avatarDownloadResult: AvatarDownloadResult,
        localIdentifiers: LocalIdentifiers,
        userProfileWriter: UserProfileWriter,
    ) async {
        let serviceId = fetchedProfile.serviceId
        let contents = fetchedProfile.contents

        await db.awaitableWrite { transaction in
            if let aci = serviceId as? Aci, let contents {
                self.updateUnidentifiedAccess(
                    aci: aci,
                    verifier: contents.unidentifiedAccessVerifier,
                    hasUnrestrictedAccess: contents.hasUnrestrictedUnidentifiedAccess,
                    tx: transaction,
                )
            }

            let avatarFilename: OptionalChange<String?>
            do {
                avatarFilename = try OWSUserProfile.consumeTemporaryAvatarFileUrl(
                    avatarDownloadResult.localFileUrl,
                    tx: transaction,
                )
            } catch {
                Logger.warn("Couldn't move downloaded avatar: \(error)")
                avatarFilename = .noChange
            }

            if !localIdentifiers.contains(serviceId: serviceId) || localIdentifiers.aci == serviceId {
                self.profileManager.updateProfile(
                    address: OWSUserProfile.insertableAddress(serviceId: serviceId, localIdentifiers: localIdentifiers),
                    decryptedProfile: contents?.decryptedProfile,
                    avatarUrl: avatarDownloadResult.avatarUrl,
                    avatarFileName: avatarFilename,
                    profileBadgeUserInfos: contents.map { .setTo($0.badges) } ?? .noChange,
                    lastFetchDate: Date(),
                    userProfileWriter: userProfileWriter,
                    tx: transaction,
                )
            }

            self.updateCapabilitiesIfNeeded(
                serviceId: serviceId,
                fetchedCapabilities: fetchedProfile.capabilities,
                localIdentifiers: localIdentifiers,
                tx: transaction,
            )

            if localIdentifiers.aci == serviceId, let contents {
                if let profileKey = contents.profileKey {
                    self.localProfileDataHashStore.setDataHash(contents.v2DataHash, profileKey: profileKey, tx: transaction)
                }
                self.reconcileLocalProfileIfNeeded(contents: contents)
            }

            if let contents, (try? self.identityManager.identityKey(for: serviceId, tx: transaction)) != contents.identityKey {
                self.identityManager.saveIdentityKey(contents.identityKey, for: serviceId, shouldUpdateStorageService: true, tx: transaction)
            }

            if
                let contents,
                let aci = serviceId as? Aci,
                let profileKey = contents.profileKey,
                !localIdentifiers.contains(serviceId: aci),
                let recipient = self.recipientStore.fetchRecipient(serviceId: aci, transaction: transaction)
            {
                self.profileEtagStore.setEtag(
                    contents.etag,
                    recipientId: recipient.id,
                    profileKey: profileKey,
                    tx: transaction,
                )
            }
        }
    }

    private func updateUnidentifiedAccess(
        aci: Aci,
        verifier: Data?,
        hasUnrestrictedAccess: Bool,
        tx: DBWriteTransaction,
    ) {
        let unidentifiedAccessMode: UnidentifiedAccessMode = {
            guard let verifier else {
                // If there is no verifier, at least one of this user's devices
                // do not support UD.
                return .disabled
            }

            if hasUnrestrictedAccess {
                return .unrestricted
            }

            guard let udAccessKey = udManager.udAccessKey(for: aci, tx: tx) else {
                return .disabled
            }

            let dataToVerify = Data(count: 32)
            let expectedVerifier = Data(HMAC<SHA256>.authenticationCode(for: dataToVerify, using: .init(data: udAccessKey.keyData)))
            guard expectedVerifier.ows_constantTimeIsEqual(to: verifier) else {
                return .disabled
            }

            return .enabled
        }()
        udManager.setUnidentifiedAccessMode(unidentifiedAccessMode, for: aci, tx: tx)
    }

    private func updateCapabilitiesIfNeeded(
        serviceId: ServiceId,
        fetchedCapabilities: [RecipientCapability: Bool],
        localIdentifiers: LocalIdentifiers,
        tx: DBWriteTransaction,
    ) {
        let registrationState = tsAccountManager.registrationState(tx: tx)
        var shouldSendProfileSync = false

        if localIdentifiers.aci == serviceId {
            // Space to detect changes to our own capabilities, and run code
            // such as migrations in response.
            //
            // See comment on `RecipientCapability.dummy`: it's always false, but lets us
            // keep this code around without the compiler complaining.
            if fetchedCapabilities[.dummy] == true {
                shouldSendProfileSync = true
            }
        }

        let recipient = recipientFetcher.fetchOrCreate(serviceId: serviceId, tx: tx)

        // Once we know a recipient's ACI, only an ACI profile fetch may update
        // its capabilities. A PNI fetch will fill in capabilities for PNI-only
        // recipients. This prevents a PNI fetch from overriding an ACI's capabilities.
        if serviceId is Aci || recipient.aci == nil {
            recipientCapabilityStore.setCapabilities(
                fetchedCapabilities,
                recipientRowId: recipient.id,
                tx: tx,
            )
        }

        if
            shouldSendProfileSync,
            registrationState.isRegistered
        {
            /// If some capability is newly enabled, we want all devices to be aware.
            /// This would happen automatically the next time those devices
            /// fetch the local profile, but we'd prefer it happen ASAP!
            syncManager.sendFetchLatestProfileSyncMessage(tx: tx)
        }
    }

    private func reconcileLocalProfileIfNeeded(contents: ProfileFetchResult.Contents) {
        guard CurrentAppContext().isMainApp else {
            return
        }
        guard tsAccountManager.registrationStateWithMaybeSneakyTransaction.isRegisteredPrimaryDevice else {
            return
        }
        self.localProfileChecker.didFetchLocalProfile(LocalProfileChecker.RemoteProfile(
            avatarUrl: contents.avatarUrl,
            decryptedProfile: contents.decryptedProfile,
            hasV2Profile: contents.v2DataHash != nil,
        ))
    }

    private func addBackgroundTask() -> OWSBackgroundTask {
        return OWSBackgroundTask(label: "\(#function)", completionBlock: { [weak self] status in
            AssertIsOnMainThread()

            guard status == .expired else {
                return
            }
            guard self != nil else {
                return
            }
            Logger.error("background task time ran out before profile fetch completed.")
        })
    }
}

// MARK: -

public struct DecryptedProfile {
    public let nameComponents: Result<(givenName: String, familyName: String?)?, Error>
    public let bio: Result<String?, Error>
    public let bioEmoji: Result<String?, Error>
    public let paymentAddressProto: Result<SSKProtoPaymentAddress?, Error>
    public let identityKey: IdentityKey
    public let phoneNumberSharing: Result<Bool?, Error>
}

// MARK: -

public struct ProfileFetchResult {
    struct Contents {
        let profileKey: ProfileKey?
        let decryptedProfile: DecryptedProfile?
        let identityKey: IdentityKey
        let avatarUrl: CdnUrl?
        let unidentifiedAccessVerifier: Data?
        let hasUnrestrictedUnidentifiedAccess: Bool
        let badges: [OWSUserProfileBadgeInfo]
        let etag: ProfileEtag?
        let v2DataHash: ProfileDataHash?
    }

    enum Profile {
        case unchanged
        case fetched(Contents)
    }

    let serviceId: ServiceId
    let capabilities: [RecipientCapability: Bool]
    let profile: Profile

    var contents: Contents? {
        switch profile {
        case .unchanged: nil
        case .fetched(let contents): contents
        }
    }

    public var decryptedProfile: DecryptedProfile? {
        return contents?.decryptedProfile
    }

    /// For profiles fetched through the legacy REST endpoints.
    init(profile: SignalServiceProfile, profileKey: ProfileKey?, avatarCdn: ProfileAvatarCdn) {
        self.serviceId = profile.serviceId
        self.capabilities = profile.capabilities
        self.profile = .fetched(Contents(
            profileKey: profileKey,
            decryptedProfile: Self.decrypt(profile: profile, profileKey: profileKey),
            identityKey: profile.identityKey,
            avatarUrl: profile.avatarUrlPath.flatMap { avatarCdn.avatarUrl(forPathOrUrl: $0) },
            unidentifiedAccessVerifier: profile.unidentifiedAccessVerifier,
            hasUnrestrictedUnidentifiedAccess: profile.hasUnrestrictedUnidentifiedAccess,
            badges: profile.profileBadgeUserInfos,
            etag: nil,
            v2DataHash: nil,
        ))
    }

    /// For profiles fetched through libsignal.
    ///
    /// - Parameter entitlementBadges: The local user's badges from their account
    ///   entitlements, including expiration and visibility. When nil, badges are
    ///   built from the profile's badge IDs alone.
    init(
        aci: Aci,
        profileKey: ProfileKey,
        fetchedProfile: FetchedProfile,
        entitlementBadges: [OWSUserProfileBadgeInfo]?,
        capabilities: [RecipientCapability: Bool],
    ) {
        let profile = fetchedProfile.profile
        self.serviceId = aci
        self.capabilities = capabilities
        self.profile = .fetched(Contents(
            profileKey: profileKey,
            decryptedProfile: DecryptedProfile(
                nameComponents: .success(profile.givenName.strippedOrNil.map { ($0, profile.familyName.strippedOrNil) }),
                bio: .success(profile.about.nilIfEmpty),
                bioEmoji: .success(profile.aboutEmoji.nilIfEmpty),
                paymentAddressProto: Result { try profile.paymentAddress.map { try SSKProtoPaymentAddress(serializedData: $0) } },
                identityKey: fetchedProfile.identityKey,
                phoneNumberSharing: .success(profile.phoneNumberSharing),
            ),
            identityKey: fetchedProfile.identityKey,
            avatarUrl: profile.avatar,
            unidentifiedAccessVerifier: fetchedProfile.unidentifiedAccessKeyFingerprint,
            hasUnrestrictedUnidentifiedAccess: fetchedProfile.unrestrictedUnidentifiedAccess,
            badges: entitlementBadges ?? profile.badgeIds.map { OWSUserProfileBadgeInfo(badgeId: $0) },
            etag: fetchedProfile.etag,
            v2DataHash: fetchedProfile.v2DataHash,
        ))
    }

    init(unchangedProfileFor aci: Aci, capabilities: [RecipientCapability: Bool]) {
        self.serviceId = aci
        self.capabilities = capabilities
        self.profile = .unchanged
    }

    private static func decrypt(profile: SignalServiceProfile, profileKey: ProfileKey?) -> DecryptedProfile? {
        guard let profileKey else {
            return nil
        }
        let hasAnyField: Bool = (
            profile.profileNameEncrypted != nil
                || profile.bioEncrypted != nil
                || profile.bioEmojiEncrypted != nil
                || profile.paymentAddressEncrypted != nil
                || profile.phoneNumberSharingEncrypted != nil,
        )
        guard hasAnyField else {
            return nil
        }
        let nameComponents = Result { try profile.profileNameEncrypted.map {
            try OWSUserProfile.decrypt(profileNameData: $0, profileKey: profileKey)
        }}
        let bio = Result { try profile.bioEncrypted.flatMap {
            try OWSUserProfile.decrypt(profileStringData: $0, profileKey: profileKey)
        }}
        let bioEmoji = Result { try profile.bioEmojiEncrypted.flatMap {
            try OWSUserProfile.decrypt(profileStringData: $0, profileKey: profileKey)
        }}
        let paymentAddressProto = Result { try profile.paymentAddressEncrypted.map {
            owsAssertDebug(!$0.isEmpty, "encrypted payment address shouldn't be empty")
            let paymentAddressData = try unpadPaymentAddressData(OWSUserProfile.decrypt(profileData: $0, profileKey: profileKey))
            return try SSKProtoPaymentAddress(serializedData: paymentAddressData)
        }}
        let phoneNumberSharing = Result { try profile.phoneNumberSharingEncrypted.map {
            try OWSUserProfile.decrypt(profileBooleanData: $0, profileKey: profileKey)
        }}
        return DecryptedProfile(
            nameComponents: nameComponents,
            bio: bio,
            bioEmoji: bioEmoji,
            paymentAddressProto: paymentAddressProto,
            identityKey: profile.identityKey,
            phoneNumberSharing: phoneNumberSharing,
        )
    }

    private static func unpadPaymentAddressData(_ paddedData: Data) throws -> Data {
        var paymentAddressData = paddedData
        guard let (dataLength, dataLengthCount) = UInt32.from(littleEndianData: paymentAddressData) else {
            throw OWSGenericError("paymentAddressData doesn't specify a length")
        }
        paymentAddressData = paymentAddressData.dropFirst(dataLengthCount)
        paymentAddressData = paymentAddressData.prefix(Int(dataLength))
        guard paymentAddressData.count == dataLength else {
            throw OWSGenericError("paymentAddressData is too short")
        }
        return paymentAddressData
    }
}

// MARK: -

extension DecryptedProfile {
    public func paymentAddress() throws -> TSPaymentAddress? {
        guard let paymentAddressProto = try paymentAddressProto.get() else {
            return nil
        }
        return try TSPaymentAddress.fromProto(paymentAddressProto, identityKey: identityKey)
    }
}
