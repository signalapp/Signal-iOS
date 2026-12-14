//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import Testing

@testable import SignalServiceKit

struct ProfileV2UploaderTests {
    private let aci = Aci.randomForTesting()
    private let profileKey = try! ProfileKey(contents: Data(repeating: 1, count: 32))
    private let oldProfileKey = try! ProfileKey(contents: Data(repeating: 2, count: 32))
    private let otherProfileKey = try! ProfileKey(contents: Data(repeating: 3, count: 32))
    private let avatarCdn = ProfileAvatarCdn(cdn0ServerUrl: "https://cdn.example")
    private let db = InMemoryDB()
    private let localProfileDataHashStore = LocalProfileDataHashStore()
    private let profilesService = MockAuthProfilesService()

    private func makeUploader(
        avatarUploader: @escaping ProfileV2Uploader.AvatarUploader = { _, _ in owsFail("unexpected upload") },
    ) -> ProfileV2Uploader {
        return ProfileV2Uploader(
            avatarCdn: avatarCdn,
            avatarUploader: avatarUploader,
            localProfileDataHashStore: localProfileDataHashStore,
            db: db,
            serviceProvider: MockServiceProvider(mockServices: [profilesService]),
        )
    }

    private func makeRequest(
        expectedProfileKey: ProfileKey?,
        avatarMutation: VersionedProfileAvatarMutation = .keepAvatar("https://cdn.example/profiles/current"),
        paymentAddress: Data? = nil,
        isPrimaryDevice: Bool = true,
    ) -> ProfileV2Uploader.Request {
        return ProfileV2Uploader.Request(
            aci: aci,
            profileKey: profileKey,
            expectedProfileKey: expectedProfileKey,
            givenName: "Ada",
            familyName: nil,
            bio: "Mathematician",
            bioEmoji: nil,
            avatarMutation: avatarMutation,
            isPhoneNumberShared: false,
            paymentAddress: paymentAddress,
            visibleBadgeIds: ["badge"],
            isPrimaryDevice: isPrimaryDevice,
        )
    }

    private func version(_ profileKey: ProfileKey) throws -> Data {
        return try profileKey.getProfileKeyVersion(userId: aci).serialize()
    }

    private func storedDataHash(profileKey: ProfileKey) -> ProfileDataHash? {
        return db.read { tx in localProfileDataHashStore.dataHash(profileKey: profileKey, tx: tx) }
    }

    private func makeFetchedProfile(v2DataHash: ProfileDataHash?) -> FetchedProfile {
        return FetchedProfile(
            profile: Profile(givenName: "", familyName: "", about: "", aboutEmoji: "", phoneNumberSharing: nil, badgeIds: []),
            v2DataHash: v2DataHash,
            identityKey: IdentityKeyPair.generate().identityKey,
            unrestrictedUnidentifiedAccess: false,
        )
    }

    @Test
    func setsProfileWithStoredDataHash() async throws {
        db.write { tx in localProfileDataHashStore.setDataHash(Data([1]), profileKey: profileKey, tx: tx) }
        let expectedVersion = try version(profileKey)
        profilesService.setProfileMocks.update { $0.append({ _, profile, dataHash, profileKeyVersion in
            #expect(profile == Profile(
                givenName: "Ada",
                familyName: "",
                about: "Mathematician",
                aboutEmoji: "",
                avatar: "https://cdn.example/profiles/current",
                phoneNumberSharing: false,
                badgeIds: ["badge"],
            ))
            #expect(dataHash == Data([1]))
            #expect(profileKeyVersion?.serialize() == expectedVersion)
            return Data([2])
        }) }

        let update = try await makeUploader().setProfile(makeRequest(expectedProfileKey: profileKey))

        guard case .noChange = update.avatarUrl else {
            Issue.record("Expected the avatar URL to be unchanged")
            return
        }
        #expect(storedDataHash(profileKey: profileKey) == Data([2]))
    }

    @Test
    func rotatingSetsWithoutDataHash() async throws {
        db.write { tx in localProfileDataHashStore.setDataHash(Data([1]), profileKey: oldProfileKey, tx: tx) }
        let expectedVersion = try version(oldProfileKey)
        profilesService.setProfileMocks.update { $0.append({ profileKey, _, dataHash, profileKeyVersion in
            #expect(profileKey.serialize() == self.profileKey.serialize())
            #expect(dataHash == nil)
            #expect(profileKeyVersion?.serialize() == expectedVersion)
            return Data([2])
        }) }

        _ = try await makeUploader().setProfile(makeRequest(expectedProfileKey: oldProfileKey))

        #expect(storedDataHash(profileKey: profileKey) == Data([2]))
    }

    @Test
    func dataConflictRefetchesDataHash() async throws {
        db.write { tx in localProfileDataHashStore.setDataHash(Data([1]), profileKey: profileKey, tx: tx) }
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfileExpectedDataWriteConflict("conflict")
        }) }
        profilesService.getProfileMocks.update { $0.append({ _, _, etag in
            #expect(etag == nil)
            return makeFetchedProfile(v2DataHash: Data([3]))
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, _, dataHash, _ in
            #expect(dataHash == Data([3]))
            return Data([4])
        }) }

        _ = try await makeUploader().setProfile(makeRequest(expectedProfileKey: profileKey))

        #expect(storedDataHash(profileKey: profileKey) == Data([4]))
    }

    @Test
    func dataConflictWithUndecodableServerProfileRetriesWithoutDataHash() async throws {
        db.write { tx in localProfileDataHashStore.setDataHash(Data([1]), profileKey: profileKey, tx: tx) }
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfileExpectedDataWriteConflict("conflict")
        }) }
        profilesService.getProfileMocks.update { $0.append({ _, _, _ in
            throw SignalError.profileCantBeDecoded("can't be decoded")
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, _, dataHash, _ in
            #expect(dataHash == nil)
            return Data([2])
        }) }

        _ = try await makeUploader().setProfile(makeRequest(expectedProfileKey: profileKey))

        #expect(storedDataHash(profileKey: profileKey) == Data([2]))
    }

    @Test
    func versionConflictOnPrimaryOverridesVersionWithExistingDataHash() async throws {
        db.write { tx in localProfileDataHashStore.setDataHash(Data([1]), profileKey: profileKey, tx: tx) }
        let serverVersion = try otherProfileKey.getProfileKeyVersion(userId: aci)
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfileExpectedVersionWriteConflict(currentProfileVersion: serverVersion, message: "conflict")
        }) }
        profilesService.getProfileMocks.update { $0.append({ _, _, _ in
            return makeFetchedProfile(v2DataHash: Data([3]))
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, _, dataHash, profileKeyVersion in
            #expect(dataHash == Data([3]))
            #expect(profileKeyVersion?.serialize() == serverVersion.serialize())
            return Data([2])
        }) }

        _ = try await makeUploader().setProfile(makeRequest(expectedProfileKey: profileKey))

        #expect(storedDataHash(profileKey: profileKey) == Data([2]))
    }

    @Test
    func versionConflictWithoutServerVersionRetriesWithoutVersion() async throws {
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfileExpectedVersionWriteConflict(currentProfileVersion: nil, message: "conflict")
        }) }
        profilesService.getProfileMocks.update { $0.append({ _, _, _ in
            throw SignalError.profileNotFound("not found")
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, _, dataHash, profileKeyVersion in
            #expect(dataHash == nil)
            #expect(profileKeyVersion == nil)
            return Data([2])
        }) }

        _ = try await makeUploader().setProfile(makeRequest(expectedProfileKey: profileKey))

        #expect(storedDataHash(profileKey: profileKey) == Data([2]))
    }

    @Test
    func versionConflictOnLinkedDeviceThrowsOutOfDate() async throws {
        let serverVersion = try otherProfileKey.getProfileKeyVersion(userId: aci)
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfileExpectedVersionWriteConflict(currentProfileVersion: serverVersion, message: "conflict")
        }) }

        await #expect(throws: ProfileUploadError.profileKeyOutOfDate) {
            _ = try await makeUploader().setProfile(makeRequest(expectedProfileKey: profileKey, isPrimaryDevice: false))
        }
        #expect(profilesService.setProfileMocks.get().isEmpty)
    }

    @Test
    func versionConflictOnLinkedDeviceAfterOtherRetriesThrowsOutOfDate() async throws {
        let serverVersion = try otherProfileKey.getProfileKeyVersion(userId: aci)
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfileExpectedDataWriteConflict("conflict")
        }) }
        profilesService.getProfileMocks.update { $0.append({ _, _, _ in
            return makeFetchedProfile(v2DataHash: Data([3]))
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfilePaymentsForbiddenInRegion("forbidden")
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, _, _, _ in
            throw SignalError.setProfileExpectedVersionWriteConflict(currentProfileVersion: serverVersion, message: "conflict")
        }) }

        await #expect(throws: ProfileUploadError.profileKeyOutOfDate) {
            _ = try await makeUploader().setProfile(makeRequest(
                expectedProfileKey: profileKey,
                paymentAddress: Data([5]),
                isPrimaryDevice: false,
            ))
        }
    }

    @Test
    func paymentsForbiddenRetriesWithoutPaymentAddress() async throws {
        profilesService.setProfileMocks.update { $0.append({ _, profile, _, _ in
            #expect(profile.paymentAddress == Data([5]))
            throw SignalError.setProfilePaymentsForbiddenInRegion("forbidden")
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, profile, _, _ in
            #expect(profile.paymentAddress == nil)
            return Data([2])
        }) }

        _ = try await makeUploader().setProfile(makeRequest(expectedProfileKey: profileKey, paymentAddress: Data([5])))

        #expect(storedDataHash(profileKey: profileKey) == Data([2]))
    }

    @Test
    func changedAvatarIsUploadedBeforeSetting() async throws {
        profilesService.getAvatarUploadFormLegacyMocks.update { $0.append({ profileKey in
            #expect(profileKey.serialize() == self.profileKey.serialize())
            return S3UploadForm(
                key: "profiles/new",
                credential: "credential",
                acl: "acl",
                algorithm: "algorithm",
                date: "date",
                policy: "policy",
                signature: "signature",
            )
        }) }
        profilesService.setProfileMocks.update { $0.append({ _, profile, _, _ in
            #expect(profile.avatar == "https://cdn.example/profiles/new")
            return Data([2])
        }) }
        let uploader = makeUploader(avatarUploader: { encryptedAvatarData, uploadForm in
            let avatarData = try OWSUserProfile.decrypt(profileData: encryptedAvatarData, profileKey: self.profileKey)
            #expect(avatarData == Data([6, 7, 8]))
            #expect(uploadForm.key == "profiles/new")
            return uploadForm.key
        })

        let update = try await uploader.setProfile(makeRequest(expectedProfileKey: profileKey, avatarMutation: .changeAvatar(Data([6, 7, 8]))))

        guard case .setTo(let avatarUrl) = update.avatarUrl else {
            Issue.record("Expected a new avatar URL")
            return
        }
        #expect(avatarUrl == "https://cdn.example/profiles/new")
    }
}
