//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

#if TESTABLE_BUILD

final class MockAuthProfilesService: AuthProfilesService {
    typealias GetProfileMock = (_ aci: Aci, _ profileKey: ProfileKey, _ etag: ProfileEtag?) async throws -> FetchedProfile?
    let getProfileMocks = AtomicValue([GetProfileMock](), lock: .init())

    func getProfile(
        aci: Aci,
        profileKey: ProfileKey,
        etag: ProfileEtag?,
        avatarCdnUrlValidationConfig: AvatarCdnUrlValidationConfig,
    ) async throws -> FetchedProfile? {
        return try await getProfileMocks.update(block: { $0.removeFirst() })(aci, profileKey, etag)
    }

    typealias SetProfileMock = (
        _ profileKey: ProfileKey,
        _ profile: Profile,
        _ expectedCurrentDataHash: ProfileDataHash?,
        _ expectedCurrentProfileKeyVersion: ProfileKeyVersion?,
    ) async throws -> ProfileDataHash
    let setProfileMocks = AtomicValue([SetProfileMock](), lock: .init())

    func setProfile(
        aci: Aci,
        profileKey: ProfileKey,
        profile: Profile,
        expectedCurrentDataHash: ProfileDataHash?,
        expectedCurrentProfileKeyVersion: ProfileKeyVersion?,
        avatarCdnUrlValidationConfig: AvatarCdnUrlValidationConfig,
    ) async throws -> ProfileDataHash {
        return try await setProfileMocks.update(block: { $0.removeFirst() })(
            profileKey,
            profile,
            expectedCurrentDataHash,
            expectedCurrentProfileKeyVersion,
        )
    }

    func getAvatarCredential(
        aci: Aci,
        keyPair: ZkCredentialKeyPair,
        rotationId: ZkCredentialKeyRotationId,
        serverPublicParams: GenericServerPublicParams,
    ) async throws -> AvatarUploadCredential {
        owsFail("not implemented")
    }

    typealias GetAvatarUploadFormLegacyMock = (_ profileKey: ProfileKey) async throws -> S3UploadForm
    let getAvatarUploadFormLegacyMocks = AtomicValue([GetAvatarUploadFormLegacyMock](), lock: .init())

    func getAvatarUploadFormLegacy(aci: Aci, profileKey: ProfileKey) async throws -> S3UploadForm {
        return try await getAvatarUploadFormLegacyMocks.update(block: { $0.removeFirst() })(profileKey)
    }
}

final class MockUnauthProfilesService: UnauthProfilesService {
    typealias GetCapabilitiesMock = (_ aci: Aci, _ auth: UserBasedAuthorization) async throws -> Set<DeviceCapability>
    let getCapabilitiesMocks = AtomicValue([GetCapabilitiesMock](), lock: .init())

    func getCapabilities(aci: Aci, auth: UserBasedAuthorization) async throws -> Set<DeviceCapability> {
        return try await getCapabilitiesMocks.update(block: { $0.removeFirst() })(aci, auth)
    }

    typealias GetProfileMock = (_ aci: Aci, _ auth: UnauthProfileAuthorization, _ etag: ProfileEtag?) async throws -> FetchedProfile?
    let getProfileMocks = AtomicValue([GetProfileMock](), lock: .init())

    func getProfile(
        aci: Aci,
        profileKey: ProfileKey,
        auth: UnauthProfileAuthorization,
        etag: ProfileEtag?,
        avatarCdnUrlValidationConfig: AvatarCdnUrlValidationConfig,
    ) async throws -> FetchedProfile? {
        return try await getProfileMocks.update(block: { $0.removeFirst() })(aci, auth, etag)
    }

    func getAvatarUploadForm(
        credential: AvatarUploadCredentialPresentation,
        uploadLength: Int32,
    ) async throws -> S3UploadForm {
        owsFail("not implemented")
    }

    func deleteAvatar(credential: AvatarUploadCredentialPresentation) async throws {
        owsFail("not implemented")
    }

    func extendAvatarTtl(credential: AvatarUploadCredentialPresentation) async throws -> CdnUrl? {
        owsFail("not implemented")
    }

    func accountExists(_ account: ServiceId) async throws -> Bool {
        owsFail("not implemented")
    }

    func getProfileKeyCredential(
        requestContext: ProfileKeyCredentialRequestContext,
        serverParams: ServerPublicParams,
    ) async throws -> ExpiringProfileKeyCredential {
        owsFail("not implemented")
    }
}

#endif
