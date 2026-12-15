//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import Testing

@testable import SignalServiceKit

struct ProfileFetcherJobTests {
    private let aci = Aci.randomForTesting()
    private let profileKey = try! ProfileKey(contents: Data(repeating: 1, count: 32))
    private let storedEtag = Data([7])
    private let db = InMemoryDB()
    private let recipientStore = RecipientStore()
    private let profileEtagStore = ProfileEtagStore()

    init() throws {
        try db.write { tx in
            let recipient = try SignalRecipient.insertRecord(aci: aci, tx: tx)
            profileEtagStore.setEtag(storedEtag, recipientId: recipient.id, profileKey: profileKey, tx: tx)
        }
    }

    private func etagToSend(target: ProfileFetcherJob.VersionedFetchTarget, skipEtag: Bool = false) -> ProfileEtag? {
        return db.read { tx in
            ProfileFetcherJob.etagToSend(
                target: target,
                profileKey: profileKey,
                skipEtag: skipEtag,
                recipientStore: recipientStore,
                profileEtagStore: profileEtagStore,
                tx: tx,
            )
        }
    }

    private func otherUser(mode: OWSUDAccess.Mode) -> ProfileFetcherJob.VersionedFetchTarget {
        return .otherUser(aci, OWSUDAccess(key: .zeroedKey, mode: mode))
    }

    @Test(arguments: [OWSUDAccess.Mode.enabled, .unrestricted])
    func sendsStoredEtagWithKnownAccessMode(mode: OWSUDAccess.Mode) {
        #expect(etagToSend(target: otherUser(mode: mode)) == storedEtag)
    }

    @Test
    func skipsEtagWithUnknownAccessMode() {
        #expect(etagToSend(target: otherUser(mode: .unknown)) == nil)
    }

    @Test
    func skipsEtagWhenAsked() {
        #expect(etagToSend(target: otherUser(mode: .enabled), skipEtag: true) == nil)
    }

    @Test
    func skipsEtagForLocalUser() {
        #expect(etagToSend(target: .localUser(aci)) == nil)
    }
}
