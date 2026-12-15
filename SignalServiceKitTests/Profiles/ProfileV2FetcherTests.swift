//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import Testing

@testable import SignalServiceKit

struct ProfileV2FetcherTests {
    private let aci = Aci.randomForTesting()
    private let profileKey = try! ProfileKey(contents: Data(repeating: 1, count: 32))
    private let authProfilesService = MockAuthProfilesService()
    private let unauthProfilesService = MockUnauthProfilesService()
    private let accountsService = MockAccountsService()

    private func makeFetcher() -> ProfileV2Fetcher {
        return ProfileV2Fetcher(
            serviceProvider: MockServiceProvider(mockServices: [authProfilesService, unauthProfilesService, accountsService]),
            avatarCdn: ProfileAvatarCdn(cdn0ServerUrl: "https://cdn.example"),
            serverPublicParams: TSConstants.serverPublicParams(),
        )
    }

    private func makeFetchedProfile() -> FetchedProfile {
        return FetchedProfile(
            profile: Profile(givenName: "Ada", familyName: "", about: "", aboutEmoji: "", phoneNumberSharing: true, badgeIds: []),
            identityKey: IdentityKeyPair.generate().identityKey,
            unrestrictedUnidentifiedAccess: false,
        )
    }

    @Test
    func recipientCapabilities() {
        let trackedCapabilities = RecipientCapability.allCases.filter { $0.deviceCapability != nil }
        #expect(ProfileV2Fetcher.recipientCapabilities([.storage]) == Dictionary(uniqueKeysWithValues: trackedCapabilities.map { ($0, false) }))
        #expect(ProfileV2Fetcher.recipientCapabilities(Set(trackedCapabilities.compactMap(\.deviceCapability))) == Dictionary(uniqueKeysWithValues: trackedCapabilities.map { ($0, true) }))
    }

    @Test
    func localProfileIncludesEntitlementsAndCapabilities() async throws {
        let fetchedProfile = makeFetchedProfile()
        authProfilesService.getProfileMocks.update { $0.append({ _, _, etag in
            #expect(etag == nil)
            return fetchedProfile
        }) }
        accountsService.getAccountEntitlementsMocks.update { $0.append({
            return AccountEntitlements(
                badges: [BadgeEntitlement(id: "badge", visible: false, expiration: TimeInterval(1_700_000_000))],
                backup: nil,
            )
        }) }
        accountsService.getAccountCapabilitiesMocks.update { $0.append({ [.adminRemoveAndDelete] }) }

        let localProfile = try await makeFetcher().fetchLocalProfile(aci: aci, profileKey: profileKey)

        #expect(localProfile.fetchedProfile == fetchedProfile)
        #expect(localProfile.badges.map(\.badgeId) == ["badge"])
        #expect(localProfile.badges.map(\.expiration) == [1_700_000_000_000])
        #expect(localProfile.badges.map(\.isVisible) == [false])
        #expect(localProfile.capabilities == ProfileV2Fetcher.recipientCapabilities([.adminRemoveAndDelete]))
    }

    @Test
    func otherProfileUsesAccessKey() async throws {
        let fetchedProfile = makeFetchedProfile()
        let accessKey = Data(repeating: 7, count: 16)
        unauthProfilesService.getProfileMocks.update { $0.append({ _, auth, etag in
            guard case .accessKey(let key) = auth else {
                Issue.record("Expected an access key")
                return nil
            }
            #expect(key == accessKey)
            #expect(etag == nil)
            return fetchedProfile
        }) }
        unauthProfilesService.getCapabilitiesMocks.update { $0.append({ _, auth in
            guard case .accessKey(let key) = auth else {
                Issue.record("Expected an access key")
                return []
            }
            #expect(key == accessKey)
            return [.replyPrivately]
        }) }

        let otherProfile = try await makeFetcher().fetchProfile(aci: aci, profileKey: profileKey, accessKey: accessKey, etag: nil)

        #expect(otherProfile.profile == .fetched(fetchedProfile))
        #expect(otherProfile.capabilities == ProfileV2Fetcher.recipientCapabilities([.replyPrivately]))
    }

    @Test
    func unchangedProfileStillFetchesCapabilities() async throws {
        unauthProfilesService.getProfileMocks.update { $0.append({ _, _, etag in
            #expect(etag == Data([1]))
            return nil
        }) }
        unauthProfilesService.getCapabilitiesMocks.update { $0.append({ _, _ in [.replyPrivately] }) }

        let otherProfile = try await makeFetcher().fetchProfile(
            aci: aci,
            profileKey: profileKey,
            accessKey: Data(repeating: 7, count: 16),
            etag: Data([1]),
        )

        #expect(otherProfile.profile == .unchanged)
        #expect(otherProfile.capabilities == ProfileV2Fetcher.recipientCapabilities([.replyPrivately]))
    }
}
