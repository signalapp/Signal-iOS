//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import XCTest

@testable import SignalServiceKit

class OWSIdentityManagerTests: SSKBaseTest {
    private var identityManager: OWSIdentityManagerImpl { DependenciesBridge.shared.identityManager as! OWSIdentityManagerImpl }

    override func setUp() {
        super.setUp()
        SSKEnvironment.shared.databaseStorageRef.write { tx in
            (DependenciesBridge.shared.registrationStateChangeManager as! RegistrationStateChangeManagerImpl).registerForTests(
                localIdentifiers: .forUnitTests,
                tx: tx,
            )
        }
    }

    func testNewEmptyKey() throws {
        let newKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        try write { transaction in
            _ = DependenciesBridge.shared.recipientIdFinder.ensureRecipientUniqueId(for: aci, tx: transaction)
            XCTAssert(try identityManager.isTrustedIdentityKey(
                newKey,
                serviceId: aci,
                direction: .outgoing,
                tx: transaction,
            ))
            XCTAssert(try identityManager.isTrustedIdentityKey(
                newKey,
                serviceId: aci,
                direction: .incoming,
                tx: transaction,
            ))
        }
    }

    func testAlreadyRegisteredKey() throws {
        let newKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        try write { transaction in
            identityManager.saveIdentityKey(newKey, for: aci, shouldUpdateStorageService: false, tx: transaction)
            XCTAssert(try identityManager.isTrustedIdentityKey(
                newKey,
                serviceId: aci,
                direction: .outgoing,
                tx: transaction,
            ))
            XCTAssert(try identityManager.isTrustedIdentityKey(
                newKey,
                serviceId: aci,
                direction: .incoming,
                tx: transaction,
            ))
        }
    }

    func testChangedKey() throws {
        let originalKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        try write { transaction in
            identityManager.saveIdentityKey(originalKey, for: aci, shouldUpdateStorageService: false, tx: transaction)

            XCTAssert(try identityManager.isTrustedIdentityKey(
                originalKey,
                serviceId: aci,
                direction: .outgoing,
                tx: transaction,
            ))
            XCTAssert(try identityManager.isTrustedIdentityKey(
                originalKey,
                serviceId: aci,
                direction: .incoming,
                tx: transaction,
            ))

            let otherKey = IdentityKeyPair.generate().identityKey

            XCTAssertThrowsError(try identityManager.isTrustedIdentityKey(
                otherKey,
                serviceId: aci,
                direction: .outgoing,
                tx: transaction,
            ), "", { error in
                switch error {
                case IdentityManagerError.identityKeyMismatchForOutgoingMessage:
                    // This is fine.
                    break
                default:
                    XCTFail("Threw the wrong type of error.")
                }
            })
            XCTAssert(try identityManager.isTrustedIdentityKey(
                otherKey,
                serviceId: aci,
                direction: .incoming,
                tx: transaction,
            ))
        }
    }

    func testIdentityKey() {
        let identityManager = DependenciesBridge.shared.identityManager

        let newKey = identityManager.generateAndPersistNewIdentityKey(for: .aci)
        XCTAssertEqual(newKey.publicKey.keyBytes.count, 32)

        let pniKey = identityManager.generateAndPersistNewIdentityKey(for: .pni)
        XCTAssertEqual(pniKey.publicKey.keyBytes.count, 32)
        XCTAssertNotEqual(pniKey.privateKey.serialize(), newKey.privateKey.serialize())

        let fetchedKey = SSKEnvironment.shared.databaseStorageRef.read { tx in identityManager.identityKeyPair(for: .aci, tx: tx)! }
        XCTAssertEqual(newKey.privateKey.serialize(), fetchedKey.privateKey.serialize())

        let fetchedPniKey = SSKEnvironment.shared.databaseStorageRef.read { tx in identityManager.identityKeyPair(for: .pni, tx: tx)! }
        XCTAssertEqual(pniKey.privateKey.serialize(), fetchedPniKey.privateKey.serialize())
    }

    func testShouldSharePhoneNumber() {
        let aliceAci = Aci.randomForTesting()
        let bobAci = Aci.randomForTesting()

        write { transaction in
            // {}
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: aliceAci, tx: transaction))
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: bobAci, tx: transaction))

            // {Alice}
            identityManager.setShouldSharePhoneNumber(with: aliceAci, tx: transaction)
            XCTAssertTrue(identityManager.shouldSharePhoneNumber(with: aliceAci, tx: transaction))
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: bobAci, tx: transaction))

            // {Alice}; redundant set shouldn't change anything.
            identityManager.setShouldSharePhoneNumber(with: aliceAci, tx: transaction)
            XCTAssertTrue(identityManager.shouldSharePhoneNumber(with: aliceAci, tx: transaction))
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: bobAci, tx: transaction))

            // {Alice, Bob}
            identityManager.setShouldSharePhoneNumber(with: bobAci, tx: transaction)
            XCTAssertTrue(identityManager.shouldSharePhoneNumber(with: aliceAci, tx: transaction))
            XCTAssertTrue(identityManager.shouldSharePhoneNumber(with: bobAci, tx: transaction))

            // {Bob}
            identityManager.clearShouldSharePhoneNumber(with: aliceAci, tx: transaction)
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: aliceAci, tx: transaction))
            XCTAssertTrue(identityManager.shouldSharePhoneNumber(with: bobAci, tx: transaction))

            // {Bob}; redundant clear shouldn't change anything.
            identityManager.clearShouldSharePhoneNumber(with: aliceAci, tx: transaction)
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: aliceAci, tx: transaction))
            XCTAssertTrue(identityManager.shouldSharePhoneNumber(with: bobAci, tx: transaction))

            // {Alice, Bob}
            identityManager.setShouldSharePhoneNumber(with: aliceAci, tx: transaction)
            // {}
            identityManager.clearShouldSharePhoneNumberForEveryone(tx: transaction)
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: aliceAci, tx: transaction))
            XCTAssertFalse(identityManager.shouldSharePhoneNumber(with: bobAci, tx: transaction))
        }
    }

    // MARK: - Received identity

    func testRecordReceivedIdentityWithRetiredKeyInsertsOneEventAndKeepsStoredKey() throws {
        let storedKey = IdentityKeyPair.generate().identityKey
        let retiredKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        try write { tx in
            identityManager.saveIdentityKey(storedKey, for: aci, shouldUpdateStorageService: false, tx: tx)
            _ = identityManager.setVerificationState(
                .verified,
                of: storedKey.publicKey.keyBytes,
                for: SignalServiceAddress(aci),
                isUserInitiatedChange: false,
                tx: tx,
            )
            let eventsBefore = identityChangeCount(for: aci, tx: tx)

            identityManager.recordReceivedIdentityKey(retiredKey, for: aci, tx: tx)
            identityManager.recordReceivedIdentityKey(retiredKey, for: aci, tx: tx)

            XCTAssertEqual(identityChangeCount(for: aci, tx: tx), eventsBefore + 1)
            XCTAssertFalse(identityChangeMessages(for: aci, tx: tx).contains { $0.wasIdentityVerified })
            XCTAssertEqual(try identityManager.identityKey(for: aci, tx: tx), storedKey)
            XCTAssertEqual(identityManager.verificationState(for: SignalServiceAddress(aci), tx: tx), .verified)
            XCTAssertEqual(lastReceivedIdentityKey(for: aci, tx: tx), retiredKey.publicKey.keyBytes)
        }
    }

    func testRecordReceivedIdentityAndSaveWithStoredKeyDoNothing() {
        let storedKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        write { tx in
            identityManager.saveIdentityKey(storedKey, for: aci, shouldUpdateStorageService: false, tx: tx)

            identityManager.recordReceivedIdentityKey(storedKey, for: aci, tx: tx)
            identityManager.saveIdentityKey(storedKey, for: aci, shouldUpdateStorageService: false, tx: tx)

            XCTAssertEqual(identityChangeCount(for: aci, tx: tx), 0)
        }
    }

    func testSaveWithStoredKeyAfterRetiredKeyInsertsOneSwitchBackEvent() {
        let storedKey = IdentityKeyPair.generate().identityKey
        let retiredKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        write { tx in
            identityManager.saveIdentityKey(storedKey, for: aci, shouldUpdateStorageService: false, tx: tx)
            identityManager.recordReceivedIdentityKey(retiredKey, for: aci, tx: tx)

            identityManager.saveIdentityKey(storedKey, for: aci, shouldUpdateStorageService: false, tx: tx)
            identityManager.saveIdentityKey(storedKey, for: aci, shouldUpdateStorageService: false, tx: tx)

            XCTAssertEqual(identityChangeCount(for: aci, tx: tx), 2)
            XCTAssertEqual(lastReceivedIdentityKey(for: aci, tx: tx), storedKey.publicKey.keyBytes)
        }
    }

    func testReplacingKeyInsertsOneEventAndResetsLastReceivedKey() {
        let oldKey = IdentityKeyPair.generate().identityKey
        let newKey = IdentityKeyPair.generate().identityKey
        let retiredKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        write { tx in
            identityManager.saveIdentityKey(oldKey, for: aci, shouldUpdateStorageService: false, tx: tx)
            identityManager.recordReceivedIdentityKey(retiredKey, for: aci, tx: tx)

            identityManager.saveIdentityKey(newKey, for: aci, shouldUpdateStorageService: false, tx: tx)
            identityManager.recordReceivedIdentityKey(newKey, for: aci, tx: tx)

            XCTAssertEqual(identityChangeCount(for: aci, tx: tx), 2)
            XCTAssertEqual(lastReceivedIdentityKey(for: aci, tx: tx), newKey.publicKey.keyBytes)
        }
    }

    func testRecordReceivedIdentityWithoutStoredIdentityDoesNothing() throws {
        let retiredKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        try write { tx in
            identityManager.recordReceivedIdentityKey(retiredKey, for: aci, tx: tx)

            XCTAssertNil(try identityManager.identityKey(for: aci, tx: tx))
            XCTAssertNil(RecipientStore().fetchRecipient(serviceId: aci, transaction: tx))
            XCTAssertEqual(identityChangeCount(for: aci, tx: tx), 0)
        }
    }

    func testLibSignalStoreForwardsRecordReceivedIdentity() throws {
        let storedKey = IdentityKeyPair.generate().identityKey
        let retiredKey = IdentityKeyPair.generate().identityKey
        let aci = Aci.randomForTesting()
        identityManager.generateAndPersistNewIdentityKey(for: .aci)
        try write { tx in
            DependenciesBridge.shared.tsAccountManager.setRegistrationId(RegistrationIdGenerator.generate(), for: .aci, tx: tx)
            identityManager.saveIdentityKey(storedKey, for: aci, shouldUpdateStorageService: false, tx: tx)

            let store = try identityManager.libSignalStore(for: .aci, tx: tx)
            try store.recordReceivedIdentity(retiredKey, for: ProtocolAddress(aci, deviceId: 1), context: tx)

            XCTAssertEqual(identityChangeCount(for: aci, tx: tx), 1)
            XCTAssertEqual(lastReceivedIdentityKey(for: aci, tx: tx), retiredKey.publicKey.keyBytes)
        }
    }

    private func identityChangeCount(for aci: Aci, tx: DBReadTransaction) -> Int {
        return identityChangeMessages(for: aci, tx: tx).count
    }

    private func identityChangeMessages(for aci: Aci, tx: DBReadTransaction) -> [TSErrorMessage] {
        guard let thread = TSContactThread.getWithContactAddress(SignalServiceAddress(aci), transaction: tx) else {
            return []
        }
        let interactions = try! InteractionFinder(threadUniqueId: thread.uniqueId)
            .fetchAllInteractions(rowIdFilter: .newest, limit: Int.max, tx: tx)
        return interactions.compactMap { $0 as? TSErrorMessage }.filter { $0.errorType == .nonBlockingIdentityChange }
    }

    private func lastReceivedIdentityKey(for aci: Aci, tx: DBReadTransaction) -> Data? {
        return identityManager.recipientIdentity(for: SignalServiceAddress(aci), tx: tx)?.lastReceivedIdentityKey
    }
}
