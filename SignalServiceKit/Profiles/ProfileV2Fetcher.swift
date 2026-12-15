//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

/// Fetches profiles, capabilities and profile key credentials through libsignal.
struct ProfileV2Fetcher {
    struct LocalProfile {
        let fetchedProfile: FetchedProfile
        let badges: [OWSUserProfileBadgeInfo]
        let capabilities: [RecipientCapability: Bool]
    }

    struct OtherProfile {
        enum Profile: Equatable {
            case unchanged
            case fetched(FetchedProfile)
        }

        let profile: Profile
        let capabilities: [RecipientCapability: Bool]
    }

    private let serviceProvider: any ServiceProvider
    private let avatarCdn: ProfileAvatarCdn
    private let serverPublicParams: ServerPublicParams

    init(
        serviceProvider: any ServiceProvider,
        avatarCdn: ProfileAvatarCdn,
        serverPublicParams: ServerPublicParams,
    ) {
        self.serviceProvider = serviceProvider
        self.avatarCdn = avatarCdn
        self.serverPublicParams = serverPublicParams
    }

    func fetchLocalProfile(aci: Aci, profileKey: ProfileKey) async throws -> LocalProfile {
        async let fetchedProfile = serviceProvider.withAuthService(.profiles) {
            try await $0.getProfile(aci: aci, profileKey: profileKey, etag: nil, avatarCdnUrlValidationConfig: avatarCdn.makeValidationConfig())
        }
        async let entitlements = serviceProvider.withAuthService(.accounts) {
            try await $0.getAccountEntitlements()
        }
        async let capabilities = serviceProvider.withAuthService(.accounts) {
            try await $0.getAccountCapabilities()
        }
        guard let fetchedProfile = try await fetchedProfile else {
            throw OWSAssertionError("Missing profile for a fetch without an etag.")
        }
        return LocalProfile(
            fetchedProfile: fetchedProfile,
            badges: try await entitlements.badges.map {
                OWSUserProfileBadgeInfo(
                    badgeId: $0.id,
                    expiration: UInt64($0.expiration * 1000),
                    isVisible: $0.visible,
                )
            },
            capabilities: Self.recipientCapabilities(try await capabilities),
        )
    }

    func fetchProfile(
        aci: Aci,
        profileKey: ProfileKey,
        accessKey: Data,
        etag: ProfileEtag?,
    ) async throws -> OtherProfile {
        async let fetchedProfile = serviceProvider.withUnauthService(.profiles) {
            try await $0.getProfile(
                aci: aci,
                profileKey: profileKey,
                auth: .accessKey(accessKey),
                etag: etag,
                avatarCdnUrlValidationConfig: avatarCdn.makeValidationConfig(),
            )
        }
        async let capabilities = serviceProvider.withUnauthService(.profiles) {
            try await $0.getCapabilities(aci: aci, auth: .accessKey(accessKey))
        }
        let profile: OtherProfile.Profile
        if let fetchedProfile = try await fetchedProfile {
            profile = .fetched(fetchedProfile)
        } else if etag != nil {
            profile = .unchanged
        } else {
            throw OWSAssertionError("Missing profile for a fetch without an etag.")
        }
        return OtherProfile(
            profile: profile,
            capabilities: Self.recipientCapabilities(try await capabilities),
        )
    }

    func fetchProfileKeyCredential(aci: Aci, profileKey: ProfileKey) async throws -> ExpiringProfileKeyCredential {
        let requestContext = try ClientZkProfileOperations(serverPublicParams: serverPublicParams)
            .createProfileKeyCredentialRequestContext(userId: aci, profileKey: profileKey)
        return try await serviceProvider.withUnauthService(.profiles) {
            try await $0.getProfileKeyCredential(requestContext: requestContext, serverParams: serverPublicParams)
        }
    }

    static func recipientCapabilities(_ deviceCapabilities: Set<DeviceCapability>) -> [RecipientCapability: Bool] {
        var result = [RecipientCapability: Bool]()
        for capability in RecipientCapability.allCases {
            if let deviceCapability = capability.deviceCapability {
                result[capability] = deviceCapabilities.contains(deviceCapability)
            }
        }
        return result
    }
}
