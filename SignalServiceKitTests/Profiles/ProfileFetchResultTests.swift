//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import Testing

@testable import SignalServiceKit

struct ProfileFetchResultTests {
    private let aci = Aci.randomForTesting()
    private let profileKey = try! ProfileKey(contents: Data(repeating: 1, count: 32))
    private let identityKey = IdentityKeyPair.generate().identityKey

    private func makeResult(profile: Profile) -> ProfileFetchResult {
        return ProfileFetchResult(
            aci: aci,
            profileKey: profileKey,
            fetchedProfile: FetchedProfile(
                profile: profile,
                etag: Data([9]),
                v2DataHash: Data([7]),
                identityKey: identityKey,
                unidentifiedAccessKeyFingerprint: Data([8]),
                unrestrictedUnidentifiedAccess: true,
            ),
            entitlementBadges: nil,
            capabilities: [.replyPrivately: true],
        )
    }

    @Test
    func emptyFieldsBecomeNil() throws {
        let result = makeResult(profile: Profile(
            givenName: "",
            familyName: "",
            about: "",
            aboutEmoji: "",
            phoneNumberSharing: nil,
            badgeIds: [],
        ))

        let decryptedProfile = try #require(result.decryptedProfile)
        #expect(try decryptedProfile.nameComponents.get() == nil)
        #expect(try decryptedProfile.bio.get() == nil)
        #expect(try decryptedProfile.bioEmoji.get() == nil)
        #expect(try decryptedProfile.phoneNumberSharing.get() == nil)
        #expect(try decryptedProfile.paymentAddressProto.get() == nil)
        #expect(try #require(result.contents).avatarUrl == nil)
    }

    @Test
    func fieldsAreMapped() throws {
        let paymentAddressBuilder = SSKProtoPaymentAddress.builder()
        paymentAddressBuilder.setMobileCoin(try SSKProtoPaymentAddressMobileCoin.builder(publicAddress: Data([1, 2]), signature: Data([3])).build())
        let paymentAddress = try paymentAddressBuilder.buildSerializedData()
        let result = makeResult(profile: Profile(
            givenName: "Ada",
            familyName: "Lovelace",
            about: "Mathematician",
            aboutEmoji: "📐",
            avatar: "https://cdn.example/profiles/abc",
            phoneNumberSharing: true,
            paymentAddress: paymentAddress,
            badgeIds: ["badge"],
        ))

        let contents = try #require(result.contents)
        let decryptedProfile = try #require(contents.decryptedProfile)
        let nameComponents = try #require(try decryptedProfile.nameComponents.get())
        #expect(nameComponents.givenName == "Ada")
        #expect(nameComponents.familyName == "Lovelace")
        #expect(try decryptedProfile.bio.get() == "Mathematician")
        #expect(try decryptedProfile.bioEmoji.get() == "📐")
        #expect(try decryptedProfile.phoneNumberSharing.get() == true)
        let paymentAddressProto = try #require(try decryptedProfile.paymentAddressProto.get())
        #expect(paymentAddressProto.mobileCoin?.publicAddress == Data([1, 2]))
        #expect(paymentAddressProto.mobileCoin?.signature == Data([3]))
        #expect(contents.avatarUrl == "https://cdn.example/profiles/abc")
        #expect(contents.badges.map(\.badgeId) == ["badge"])
        #expect(contents.unidentifiedAccessVerifier == Data([8]))
        #expect(contents.hasUnrestrictedUnidentifiedAccess)
        #expect(contents.etag == Data([9]))
        #expect(contents.v2DataHash == Data([7]))
        #expect(result.capabilities == [.replyPrivately: true])
    }

    @Test
    func namesAreTrimmed() throws {
        let result = makeResult(profile: Profile(
            givenName: " Ada\n",
            familyName: "\t ",
            about: "",
            aboutEmoji: "",
            phoneNumberSharing: nil,
            badgeIds: [],
        ))

        let decryptedProfile = try #require(result.decryptedProfile)
        let nameComponents = try #require(try decryptedProfile.nameComponents.get())
        #expect(nameComponents.givenName == "Ada")
        #expect(nameComponents.familyName == nil)
    }
}
