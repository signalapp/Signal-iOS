//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

enum ProfileUploadError: Error {
    /// Another device changed the profile key and this device hasn't learned
    /// the new one yet.
    case profileKeyOutOfDate
}

struct ProfileV2Uploader {
    struct Request {
        var aci: Aci
        /// The key to set the profile with.
        var profileKey: ProfileKey
        /// The key we expect the server to have, if any. It differs from
        /// `profileKey` when rotating.
        var expectedProfileKey: ProfileKey?
        var givenName: String?
        var familyName: String?
        var bio: String?
        var bioEmoji: String?
        var avatarMutation: VersionedProfileAvatarMutation
        var isPhoneNumberShared: Bool
        /// A serialized `PaymentAddress` proto.
        var paymentAddress: Data?
        var visibleBadgeIds: [String]
        var isPrimaryDevice: Bool
    }

    typealias AvatarUploader = (_ encryptedAvatarData: Data, _ uploadForm: Upload.CDN0.Form) async throws -> String

    private let avatarCdn: ProfileAvatarCdn
    private let avatarUploader: AvatarUploader
    private let localProfileDataHashStore: LocalProfileDataHashStore
    private let db: any DB
    private let serviceProvider: any ServiceProvider

    init(
        avatarCdn: ProfileAvatarCdn,
        avatarUploader: @escaping AvatarUploader,
        localProfileDataHashStore: LocalProfileDataHashStore,
        db: any DB,
        serviceProvider: any ServiceProvider,
    ) {
        self.avatarCdn = avatarCdn
        self.avatarUploader = avatarUploader
        self.localProfileDataHashStore = localProfileDataHashStore
        self.db = db
        self.serviceProvider = serviceProvider
    }

    func setProfile(_ request: Request) async throws -> VersionedProfileUpdate {
        let aci = request.aci
        let profileKey = request.profileKey

        let avatarUrl: CdnUrl?
        let avatarUrlChange: OptionalChange<CdnUrl?>
        switch request.avatarMutation {
        case .keepAvatar(let currentAvatarUrl):
            avatarUrl = currentAvatarUrl
            avatarUrlChange = .noChange
        case .clearAvatar:
            avatarUrl = nil
            avatarUrlChange = .setTo(nil)
        case .changeAvatar(let avatarData):
            avatarUrl = try await uploadAvatar(avatarData, aci: aci, profileKey: profileKey)
            avatarUrlChange = .setTo(avatarUrl)
        }

        var profile = Profile(
            givenName: request.givenName ?? "",
            familyName: request.familyName ?? "",
            about: request.bio ?? "",
            aboutEmoji: request.bioEmoji ?? "",
            avatar: avatarUrl,
            phoneNumberSharing: request.isPhoneNumberShared,
            paymentAddress: request.paymentAddress,
            badgeIds: request.visibleBadgeIds,
        )
        var expectedProfileKeyVersion = try request.expectedProfileKey?.getProfileKeyVersion(userId: aci)
        var expectedDataHash = db.read { tx in localProfileDataHashStore.dataHash(profileKey: profileKey, tx: tx) }

        var hasRefetchedDataHash = false
        var hasOverriddenProfileKeyVersion = false
        while true {
            do {
                let dataHash = try await serviceProvider.withAuthService(.profiles) { [profile, expectedDataHash, expectedProfileKeyVersion] in
                    try await $0.setProfile(
                        aci: aci,
                        profileKey: profileKey,
                        profile: profile,
                        expectedCurrentDataHash: expectedDataHash,
                        expectedCurrentProfileKeyVersion: expectedProfileKeyVersion,
                        avatarCdnUrlValidationConfig: avatarCdn.makeValidationConfig(),
                    )
                }
                await db.awaitableWrite { tx in
                    localProfileDataHashStore.setDataHash(dataHash, profileKey: profileKey, tx: tx)
                }
                return VersionedProfileUpdate(avatarUrl: avatarUrlChange)
            } catch SignalError.setProfileExpectedDataWriteConflict where !hasRefetchedDataHash {
                Logger.warn("Profile data hash conflict; refetching")
                expectedDataHash = try await fetchDataHash(aci: aci, profileKey: profileKey)
                hasRefetchedDataHash = true
            } catch SignalError.setProfileExpectedVersionWriteConflict where !request.isPrimaryDevice {
                throw ProfileUploadError.profileKeyOutOfDate
            } catch SignalError.setProfileExpectedVersionWriteConflict(let currentProfileKeyVersion, _) where !hasOverriddenProfileKeyVersion {
                Logger.warn("Profile key version conflict; overriding")
                expectedProfileKeyVersion = currentProfileKeyVersion
                expectedDataHash = try await fetchDataHash(aci: aci, profileKey: profileKey)
                hasOverriddenProfileKeyVersion = true
            } catch SignalError.setProfilePaymentsForbiddenInRegion where profile.paymentAddress != nil {
                Logger.warn("Payments aren't allowed in this region; retrying without a payment address")
                profile.paymentAddress = nil
            }
        }
    }

    private func uploadAvatar(_ avatarData: Data, aci: Aci, profileKey: ProfileKey) async throws -> CdnUrl {
        guard let avatarKey = Aes256Key(data: profileKey.serialize()) else {
            throw OWSAssertionError("Invalid profile key")
        }
        let encryptedAvatarData = try OWSUserProfile.encrypt(profileData: avatarData, profileKey: avatarKey)
        let uploadForm = try await serviceProvider.withAuthService(.profiles) {
            try await $0.getAvatarUploadFormLegacy(aci: aci, profileKey: profileKey)
        }
        let avatarUrlPath = try await avatarUploader(encryptedAvatarData, Upload.CDN0.Form(s3UploadForm: uploadForm))
        return avatarCdn.avatarUrl(forPath: avatarUrlPath)
    }

    private func fetchDataHash(aci: Aci, profileKey: ProfileKey) async throws -> ProfileDataHash? {
        let fetchedProfile: FetchedProfile?
        do {
            fetchedProfile = try await serviceProvider.withAuthService(.profiles) {
                try await $0.getProfile(
                    aci: aci,
                    profileKey: profileKey,
                    etag: nil,
                    avatarCdnUrlValidationConfig: avatarCdn.makeValidationConfig(),
                )
            }
        } catch SignalError.profileNotFound, SignalError.profileCantBeDecoded {
            return nil
        }
        return fetchedProfile?.v2DataHash
    }
}
