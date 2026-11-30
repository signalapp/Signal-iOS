//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SignalRingRTC
import Testing
import XCTest

@testable import SignalServiceKit

private class MockStorageServiceManager: StorageServiceManager {
    var chatFolderIds = Set<UUID>()

    func setLocalIdentifiers(_ localIdentifiers: LocalIdentifiers) {}
    func registerForCron(_ cron: Cron) {}
    func currentManifestVersion(tx: DBReadTransaction) -> UInt64 { 0 }
    func currentManifestHasRecordIkm(tx: DBReadTransaction) -> Bool { false }
    func recordPendingUpdates(updatedRecipientUniqueIds: [RecipientUniqueId]) {}
    func recordPendingUpdates(updatedAddresses: [SignalServiceAddress]) {}
    func recordPendingUpdates(updatedGroupV2MasterKeys: [GroupMasterKey]) {}
    func recordPendingInsertions(forGroupMasterKeys groupMasterKeys: [GroupMasterKey]) {}
    func recordPendingUpdates(updatedStoryDistributionListIds: [Data]) {}
    func recordPendingUpdates(installedStickerPackIds: [StickerPackId]) {}
    func recordPendingUpdates(callLinkRootKeys: [CallLinkRootKey]) {}
    func recordPendingUpdates(chatFolderIds: some Collection<UUID>) { self.chatFolderIds.formUnion(chatFolderIds) }
    func recordPendingUpdates(hiddenStickerPackIds: [StickerPackId]) {}
    func recordPendingUpdates(favoriteStickerIds: [FavoriteStickerId]) {}
    func recordPendingLocalAccountUpdates() {}
    func backupPendingChanges(authedAccount: AuthedAccount) {}
    func resetLocalData(transaction: DBWriteTransaction) {}
    func restoreOrCreateManifestIfNecessary(authedAccount: AuthedAccount, masterKeySource: StorageService.MasterKeySource) async throws { throw OWSGenericError("Not implemented.") }
    func rotateManifest(mode: ManifestRotationMode, authedAccount: AuthedAccount) async throws { throw OWSGenericError("Not implemented.") }
    func waitForPendingRestores() async throws { throw OWSGenericError("Not implemented.") }
    func waitForSteadyState() async throws(CancellationError) { fatalError("Not implemented.") }
}

private class TestDependencies {
    let chatFolderManager: ChatFolderManager
    let chatFolderStore = ChatFolderStore()
    let identityManager: MockIdentityManager
    let mockDB = InMemoryDB()
    let recipientMerger: RecipientMerger
    let recipientStore = RecipientStore()
    let recipientFetcher: RecipientFetcher
    let recipientIdFinder: RecipientIdFinder
    let sessionStore: SignalServiceKit.SessionStore
    let storageServiceManager = MockStorageServiceManager()
    let threadStore: MockThreadStore
    let threadMerger: ThreadMerger

    init(observers: [RecipientMergeObserver] = []) {
        let searchableNameIndexer = MockSearchableNameIndexer()
        recipientFetcher = RecipientFetcher(
            recipientStore: recipientStore,
            searchableNameIndexer: searchableNameIndexer,
        )
        recipientIdFinder = RecipientIdFinder(recipientStore: recipientStore, recipientFetcher: recipientFetcher)
        identityManager = MockIdentityManager(recipientIdFinder: recipientIdFinder)
        identityManager.recipientIdentities = [:]
        identityManager.sessionSwitchoverMessages = []
        sessionStore = SignalServiceKit.SessionStore()
        threadStore = MockThreadStore()
        threadMerger = ThreadMerger.forUnitTests(
            threadStore: threadStore,
        )
        chatFolderManager = ChatFolderManager(
            chatFolderStore: chatFolderStore,
            dateProvider: Date.provider,
            recipientStore: recipientStore,
            recipientFetcher: recipientFetcher,
            storageServiceManager: storageServiceManager,
            threadStore: threadStore,
        )
        recipientMerger = RecipientMergerImpl(
            appliers: [
                SessionStoreRecipientMergeApplier(sessionStore: sessionStore, localIdentity: .aci),
                identityManager,
                chatFolderManager,
            ],
            chatFolderManager: chatFolderManager,
            identityManager: identityManager,
            observers: RecipientMergerImpl.Observers(
                preThreadMerger: [],
                threadMerger: threadMerger,
                postThreadMerger: observers,
            ),
            recipientStore: recipientStore,
            recipientFetcher: recipientFetcher,
            searchableNameIndexer: searchableNameIndexer,
            sessionStore: sessionStore,
            storageServiceManager: storageServiceManager,
        )
    }
}

class RecipientMergerTest: XCTestCase {
    func testTwoWayMergeCases() {
        let localIdentifiers = LocalIdentifiers.forUnitTests
        let aci_A = Aci.constantForTesting("00000000-0000-4000-8000-00000000000A")
        let aci_B = Aci.constantForTesting("00000000-0000-4000-8000-00000000000B")
        let aciMe = localIdentifiers.aci
        let e164_A = E164("+16505550101")!
        let e164_B = E164("+16505550102")!
        let e164Me = E164(localIdentifiers.phoneNumber!)!

        enum TrustLevel {
            case high
            case low
        }

        // Taken from the "ACI-E164 Merging Test Cases" document.
        let testCases: [(
            trustLevel: TrustLevel,
            mergeRequest: (aci: Aci?, phoneNumber: E164?),
            initialState: [(rowId: Int64, aci: Aci?, phoneNumber: E164?)],
            finalState: [(rowId: Int64, aci: Aci?, phoneNumber: E164?)],
        )] = [
            (.high, (aci_A, nil), [], [(1, aci_A, nil)]),
            (.low, (aci_A, nil), [], [(1, aci_A, nil)]),
            (.high, (nil, e164_A), [], [(1, nil, e164_A)]),
            (.low, (nil, e164_A), [], [(1, nil, e164_A)]),
            (.high, (aci_A, e164_A), [], [(1, aci_A, e164_A)]),
            (.low, (aci_A, e164_A), [], [(1, aci_A, nil)]),
            (.high, (aci_A, e164_A), [(1, aci_A, nil)], [(1, aci_A, e164_A)]),
            (.low, (aci_A, e164_A), [(1, aci_A, nil)], [(1, aci_A, nil)]),
            (.high, (aci_A, e164_B), [(1, aci_A, e164_A)], [(1, aci_A, e164_B)]),
            (.low, (aci_A, e164_B), [(1, aci_A, e164_A)], [(1, aci_A, e164_A)]),
            (.high, (aci_A, e164_A), [(1, nil, e164_A)], [(1, aci_A, e164_A)]),
            (.low, (aci_A, e164_A), [(1, nil, e164_A)], [(1, nil, e164_A), (2, aci_A, nil)]),
            (.high, (aci_B, e164_A), [(1, aci_A, e164_A)], [(1, aci_A, nil), (2, aci_B, e164_A)]),
            (.low, (aci_B, e164_A), [(1, aci_A, e164_A)], [(1, aci_A, e164_A), (2, aci_B, nil)]),
            (.high, (aci_B, e164Me), [(1, aciMe, e164Me)], [(1, aciMe, e164Me), (2, aci_B, nil)]),
            (.low, (aci_B, e164Me), [(1, aciMe, e164Me)], [(1, aciMe, e164Me), (2, aci_B, nil)]),
            (.high, (aci_A, e164_A), [(1, aci_A, e164_A)], [(1, aci_A, e164_A)]),
            (.low, (aci_A, e164_A), [(1, aci_A, e164_A)], [(1, aci_A, e164_A)]),
            (.high, (aci_A, e164_A), [(1, aci_A, nil), (2, nil, e164_A)], [(1, aci_A, e164_A)]),
            (.low, (aci_A, e164_A), [(1, aci_A, nil), (2, nil, e164_A)], [(1, aci_A, nil), (2, nil, e164_A)]),
            (.high, (aci_A, e164_A), [(1, aci_A, e164_B), (2, aci_B, e164_A)], [(1, aci_A, e164_A), (2, aci_B, nil)]),
            (.low, (aci_A, e164_A), [(1, aci_A, e164_B), (2, aci_B, e164_A)], [(1, aci_A, e164_B), (2, aci_B, e164_A)]),
            (.high, (aci_A, e164_A), [(1, aci_A, e164_B), (2, nil, e164_A)], [(1, aci_A, e164_A)]),
            (.high, (aci_A, e164Me), [(1, aciMe, e164Me), (2, aci_A, nil)], [(1, aciMe, e164Me), (2, aci_A, nil)]),
            (.low, (aci_A, e164Me), [(1, aciMe, e164Me), (2, aci_A, nil)], [(1, aciMe, e164Me), (2, aci_A, nil)]),
        ]

        for (idx, testCase) in testCases.enumerated() {
            let d = TestDependencies()
            func run(transaction: DBWriteTransaction) {
                for initialRecipient in testCase.initialState {
                    let recipient = try! SignalRecipient.insertRecord(
                        aci: initialRecipient.aci,
                        phoneNumber: initialRecipient.phoneNumber,
                        pni: nil,
                        tx: transaction,
                    )
                    XCTAssertEqual(recipient.id.rawValue, initialRecipient.rowId, "\(testCase)")
                }

                switch (testCase.trustLevel, testCase.mergeRequest.aci, testCase.mergeRequest.phoneNumber) {
                case (.high, let aci?, let phoneNumber?):
                    _ = d.recipientMerger.applyMergeFromContactSync(
                        localIdentifiers: localIdentifiers,
                        aci: aci,
                        phoneNumber: phoneNumber,
                        tx: transaction,
                    )
                case (_, let aci?, _):
                    _ = d.recipientFetcher.fetchOrCreate(serviceId: aci, tx: transaction)
                case (_, _, let phoneNumber):
                    _ = d.recipientFetcher.fetchOrCreate(phoneNumber: phoneNumber!, tx: transaction)
                }

                var recipientTable = [SignalRecipient.RowId: SignalRecipient]()
                d.recipientStore.enumerateAll(tx: transaction) {
                    recipientTable[$0.id] = $0
                }

                for finalRecipient in testCase.finalState.reversed() {
                    let signalRecipient = recipientTable.removeValue(forKey: .constantForTesting(finalRecipient.rowId))
                    XCTAssertEqual(signalRecipient?.aci, finalRecipient.aci, "\(idx)")
                    XCTAssertEqual(signalRecipient?.phoneNumber?.stringValue, finalRecipient.phoneNumber?.stringValue, "\(idx)")
                }
                XCTAssert(recipientTable.isEmpty, "\(idx)")
            }
            d.mockDB.write { run(transaction: $0) }
        }
    }

    func testNotifier() {
        let recipientMergeNotifier = RecipientMergeNotifier()
        let d = TestDependencies(observers: [recipientMergeNotifier])

        let aci = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a1")
        let phoneNumber = E164("+16505550101")!
        let pni = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b1")

        let observerThatWillFail = NotificationCenter.default.addObserver(
            forName: .didLearnRecipientAssociation,
            object: recipientMergeNotifier,
            queue: nil,
            using: { _ in XCTFail("Unexpected notification!") },
        )
        d.mockDB.write { tx in
            _ = d.recipientMerger.applyMergeFromSealedSender(
                localIdentifiers: .forUnitTests,
                aci: aci,
                phoneNumber: nil,
                tx: tx,
            )
        }
        NotificationCenter.default.removeObserver(observerThatWillFail)

        let notificationExpectation = XCTNSNotificationExpectation(name: .didLearnRecipientAssociation)
        notificationExpectation.expectedFulfillmentCount = 2
        notificationExpectation.assertForOverFulfill = true
        d.mockDB.write { tx in
            _ = d.recipientMerger.applyMergeFromContactDiscovery(
                localIdentifiers: .forUnitTests,
                phoneNumber: phoneNumber,
                pni: pni,
                aci: aci,
                tx: tx,
            )
        }

        wait(for: [notificationExpectation], timeout: 1)
    }

    func testAciPhoneNumberSafetyNumberChange() {
        let ac1 = Aci.constantForTesting("00000000-0000-4000-8000-00000000000A")
        let ac2 = Aci.constantForTesting("00000000-0000-4000-8000-00000000000B")
        let ik1 = IdentityKey(publicKey: IdentityKeyPair.generate().publicKey)
        let ik2 = IdentityKey(publicKey: IdentityKeyPair.generate().publicKey)
        let pn1 = E164("+16505550101")!
        let pn2 = E164("+16505550102")!

        let testCases: [(
            initialState: [(aci: Aci?, phoneNumber: E164?, identityKey: IdentityKey?)],
            shouldInsertEvent: Bool,
        )] = [
            ([(ac1, nil, ik1), (nil, pn1, ik2)], true),
            ([(ac1, nil, ik1), (nil, pn1, ik1)], false),
            ([(ac1, nil, ik1), (nil, pn1, nil)], false),
            ([(ac1, nil, nil), (nil, pn1, ik1)], false),
            ([(ac1, pn2, ik1), (nil, pn1, ik1)], false),
            ([(ac1, pn2, ik1), (nil, pn1, ik2)], true),
            ([(ac1, nil, ik1), (ac2, pn1, ik1)], false),
            ([(ac1, nil, ik1), (ac2, pn1, ik2)], false),
        ]

        for testCase in testCases {
            let d = TestDependencies()

            d.identityManager.identityChangeInfoMessages = []

            d.mockDB.write { tx in
                for initialState in testCase.initialState {
                    let recipient = try! SignalRecipient.insertRecord(
                        aci: initialState.aci,
                        phoneNumber: initialState.phoneNumber,
                        pni: nil,
                        tx: tx,
                    )
                    if let identityKey = initialState.identityKey {
                        d.identityManager.recipientIdentities[recipient.uniqueId] = OWSRecipientIdentity(
                            uniqueId: recipient.uniqueId,
                            identityKey: identityKey.publicKey.keyBytes,
                            isFirstKnownKey: true,
                            createdAt: Date(),
                            verificationState: .default,
                        )
                        d.sessionStore.upsertSession(
                            forRecipientId: recipient.id,
                            deviceId: .primary,
                            localIdentity: .aci,
                            recordData: Data(),
                            tx: tx,
                        )
                    }
                }

                let mergedRecipient = d.recipientMerger.applyMergeFromSealedSender(
                    localIdentifiers: .forUnitTests,
                    aci: ac1,
                    phoneNumber: pn1,
                    tx: tx,
                )

                XCTAssertEqual(d.identityManager.identityChangeInfoMessages, testCase.shouldInsertEvent ? [ac1] : [])
                XCTAssertEqual(try! d.identityManager.identityKey(for: ac1, tx: tx), ik1)
                XCTAssertTrue(d.sessionStore.hasSessionRecords(forRecipientId: mergedRecipient.id, localIdentity: .aci, tx: tx))
            }
        }
    }

    func testAciPhoneNumberPniMerges() throws {
        let aci1 = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a1")
        let pni1 = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b1")
        let phone1 = E164("+16505550101")!
        let phone2 = E164("+16505550102")!

        let testCases: [(
            initialState: [(aci: Aci?, phoneNumber: E164?, pni: Pni?)],
            includeAci: Bool,
            finalState: [(aci: Aci?, phoneNumber: E164?, pni: Pni?)?],
        )] = [
            // If they're already associated, do nothing.
            ([(aci1, phone1, pni1)], false, [(aci1, phone1, pni1)]),
            ([(aci1, phone1, pni1)], true, [(aci1, phone1, pni1)]),
            ([(nil, phone1, pni1)], false, [(nil, phone1, pni1)]),
            ([(aci1, phone1, pni1)], true, [(aci1, phone1, pni1)]),

            // If the PNI doesn't exist anywhere, just add it.
            ([(aci1, phone1, nil)], false, [(aci1, phone1, pni1)]),
            ([(aci1, phone1, nil)], true, [(aci1, phone1, pni1)]),

            // If the PNI exists elsewhere, steal it.
            ([(nil, phone1, nil), (nil, phone2, pni1)], false, [(nil, phone1, pni1), (nil, phone2, nil)]),

            // If the PNI exists, steal it if possible.
            ([(nil, nil, pni1)], false, [(nil, phone1, pni1)]),
            ([(nil, phone2, pni1)], false, [(nil, phone2, nil), (nil, phone1, pni1)]),
            ([(aci1, nil, pni1)], false, [(aci1, phone1, pni1)]),

            // If nothing exists, create it.
            ([], false, [(nil, phone1, pni1)]),
        ]

        for testCase in testCases {
            let d = TestDependencies()
            let mergedRecipient = d.mockDB.write { tx in
                for initialState in testCase.initialState {
                    _ = try! SignalRecipient.insertRecord(
                        aci: initialState.aci,
                        phoneNumber: initialState.phoneNumber,
                        pni: initialState.pni,
                        tx: tx,
                    )
                }
                return d.recipientMerger.applyMergeFromContactDiscovery(
                    localIdentifiers: .forUnitTests,
                    phoneNumber: phone1,
                    pni: pni1,
                    aci: testCase.includeAci ? aci1 : nil,
                    tx: tx,
                )
            }

            // Make sure the returned recipient has the correct details.
            XCTAssertEqual(mergedRecipient?.phoneNumber?.stringValue, phone1.stringValue)
            XCTAssertEqual(mergedRecipient?.pni, pni1)
            if testCase.includeAci { XCTAssertEqual(mergedRecipient?.aci, aci1) }

            var recipientTable = [SignalRecipient.RowId: SignalRecipient]()
            d.mockDB.read { tx in
                d.recipientStore.enumerateAll(tx: tx) {
                    recipientTable[$0.id] = $0
                }
            }

            // Make sure all the recipients have been updated properly.
            for (idx, finalState) in testCase.finalState.enumerated() {
                let recipient = try XCTUnwrap(recipientTable.removeValue(forKey: .constantForTesting(Int64(idx + 1))))
                XCTAssertEqual(recipient.phoneNumber?.stringValue, finalState?.phoneNumber?.stringValue)
                XCTAssertEqual(recipient.pni, finalState?.pni)
                XCTAssertEqual(recipient.aci, finalState?.aci)
            }
            XCTAssert(recipientTable.isEmpty)
        }
    }

    func testSessionSwitchoverEvents() throws {
        let aci1 = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a1")
        let phone1 = E164("+16505550101")!
        let pni1 = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b1")

        let aci2 = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a2")
        let phone2 = E164("+16505550102")!
        let pni2 = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b2")

        struct TestCase {
            let mergeRequest: (aci: Aci?, phoneNumber: E164, pni: Pni)
            let hasSession: [Int]
            let needsEvent: [Int]
            let lineNumber: Int

            init(
                _ mergeRequest: (aci: Aci?, phoneNumber: E164, pni: Pni),
                hasSession: [Int],
                needsEvent: [Int],
                _ lineNumber: Int = #line,
            ) {
                self.mergeRequest = mergeRequest
                self.hasSession = hasSession
                self.needsEvent = needsEvent
                self.lineNumber = lineNumber
            }
        }

        let testCases: [TestCase] = [
            // If there's no session, there's no session switchover.
            TestCase((aci1, phone1, pni1), hasSession: [], needsEvent: []),
            // If there's a session, there's a session switchover.
            TestCase((aci1, phone1, pni1), hasSession: [1], needsEvent: [1]),
            // If we're already communicating with the aci, there's no switchover.
            TestCase((aci2, phone2, pni1), hasSession: [2], needsEvent: []),
            // But the source of the pni might need one if it had a session.
            TestCase((aci2, phone2, pni1), hasSession: [1, 2], needsEvent: [1]),
            // If we do a thread merge, we can skip the session switchover.
            TestCase((aci2, phone1, pni1), hasSession: [1, 2], needsEvent: []),
        ]

        for testCase in testCases {
            Logger.verbose("Starting test case from line \(testCase.lineNumber)")
            defer { Logger.flush() }

            let d = TestDependencies()
            let recipients = d.mockDB.write { tx in
                let recipient1 = try! SignalRecipient.insertRecord(aci: nil, phoneNumber: phone1, pni: pni1, tx: tx)
                let recipient2 = try! SignalRecipient.insertRecord(aci: aci2, phoneNumber: phone2, pni: pni2, tx: tx)
                return [recipient1, recipient2]
            }

            d.mockDB.write { tx in
                for recipientNumber in testCase.hasSession {
                    let recipient = recipients.dropFirst(recipientNumber - 1).first!
                    d.sessionStore.upsertSession(
                        forRecipientId: recipient.id,
                        deviceId: .primary,
                        localIdentity: .aci,
                        recordData: Data(),
                        tx: tx,
                    )
                    let thread = TSContactThread(contactAddress: SignalServiceAddress(
                        serviceId: recipient.aci ?? recipient.pni,
                        phoneNumber: recipient.phoneNumber?.stringValue,
                        cache: SignalServiceAddressCache(),
                    ))
                    thread.shouldThreadBeVisible = true
                    d.threadStore.insertThread(thread)
                }
            }

            d.mockDB.write { tx in
                _ = d.recipientMerger.applyMergeFromContactDiscovery(
                    localIdentifiers: .forUnitTests,
                    phoneNumber: testCase.mergeRequest.phoneNumber,
                    pni: testCase.mergeRequest.pni,
                    aci: testCase.mergeRequest.aci,
                    tx: tx,
                )
            }

            for recipientNumberNeedingEvent in testCase.needsEvent {
                let recipientNeedingEvent = recipients.dropFirst(recipientNumberNeedingEvent - 1).first!
                let foundRecipient = d.identityManager.sessionSwitchoverMessages.removeFirst(where: { recipient, _ in
                    recipient.uniqueId == recipientNeedingEvent.uniqueId
                })
                XCTAssertNotNil(foundRecipient)
            }
            XCTAssertEqual(d.identityManager.sessionSwitchoverMessages.count, 0)
        }
    }

    func testPniSignatureMerge() throws {
        let aci = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a1")

        let phoneNumber = E164("+16505550101")!
        let pni = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b1")

        let d = TestDependencies()
        let aciRecipient = d.mockDB.write { tx in
            let aciRecipient = try! SignalRecipient.insertRecord(aci: aci, tx: tx)
            d.sessionStore.upsertSession(
                forRecipientId: aciRecipient.id,
                deviceId: .primary,
                localIdentity: .aci,
                recordData: Data(),
                tx: tx,
            )

            let pniRecipient = try! SignalRecipient.insertRecord(phoneNumber: phoneNumber, pni: pni, tx: tx)
            d.sessionStore.upsertSession(
                forRecipientId: pniRecipient.id,
                deviceId: .primary,
                localIdentity: .aci,
                recordData: Data(),
                tx: tx,
            )

            return aciRecipient
        }

        d.mockDB.write { tx in
            d.recipientMerger.applyMergeFromPniSignature(localIdentifiers: .forUnitTests, aci: aci, pni: pni, tx: tx)
        }

        var recipientTable = [SignalRecipient.RowId: SignalRecipient]()
        d.mockDB.read { tx in
            d.recipientStore.enumerateAll(tx: tx) {
                recipientTable[$0.id] = $0
            }
        }

        XCTAssertEqual(recipientTable.values.map({ $0.uniqueId }), [aciRecipient.uniqueId])
        XCTAssertEqual(d.identityManager.sessionSwitchoverMessages.count, 0)
    }

    func testChatFolderKeepsAChatWhoseRecipientMerges() throws {
        let aci = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a1")
        let phoneNumber = E164("+16505550101")!
        let pni = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b1")

        let d = TestDependencies()

        // Message a new contact by phone number, so we learn their PNI.
        let thread = d.mockDB.write { tx in
            _ = try! SignalRecipient.insertRecord(phoneNumber: phoneNumber, pni: pni, tx: tx)
            let thread = TSContactThread(contactAddress: SignalServiceAddress(
                serviceId: pni,
                phoneNumber: phoneNumber.stringValue,
                cache: SignalServiceAddressCache(),
            ))
            d.threadStore.insertThread(thread)
            return thread
        }

        // Add their chat to a folder.
        let folder = d.mockDB.write { tx in
            let folder = d.chatFolderStore.insertCustomFolderRecord(
                chatFolderId: UUID(),
                name: "Work",
                position: 1,
                showOnlyUnread: false,
                showMutedChats: true,
                includeAllIndividualChats: false,
                includeAllGroupChats: false,
                deletedAtTimestampMs: 0,
                tx: tx,
            )
            d.chatFolderManager.setMembership(.included, thread: thread, folderRowId: folder.id, tx: tx)
            return folder
        }

        // They accept the message request and reply, so we learn their ACI.
        // Their message creates a recipient for the ACI, and its PNI signature
        // merges the two recipients.
        let aciRecipient = d.mockDB.write { tx in
            let aciRecipient = try! SignalRecipient.insertRecord(aci: aci, tx: tx)
            d.recipientMerger.applyMergeFromPniSignature(localIdentifiers: .forUnitTests, aci: aci, pni: pni, tx: tx)
            return aciRecipient
        }

        // The folder's membership moved to the merged recipient, and still
        // shows the same chat.
        let memberships = d.mockDB.read { d.chatFolderStore.fetchMemberships(folderRowId: folder.id, tx: $0) }
        XCTAssertEqual(memberships.map(\.chat), [.contact(recipientRowId: aciRecipient.id)])
        let fetched = try XCTUnwrap(d.mockDB.read { d.chatFolderManager.fetch(chatFolderId: folder.chatFolderId, tx: $0) })
        XCTAssertEqual(fetched.includedThreadRowIds, [thread.sqliteRowId!])
        XCTAssertEqual(d.storageServiceManager.chatFolderIds, [folder.chatFolderId])
    }

    func testChatFolderIsUpdatedWhenAMemberLearnsItsAci() {
        let d = TestDependencies()
        let folder = insertChatFolders(d, memberPhoneNumber: phone1, memberPni: pni1)

        d.mockDB.write { tx in
            _ = d.recipientMerger.applyMergeFromContactDiscovery(localIdentifiers: .forUnitTests, phoneNumber: phone1, pni: pni1, aci: aci1, tx: tx)
        }

        XCTAssertEqual(d.storageServiceManager.chatFolderIds, [folder.chatFolderId])
    }

    func testChatFolderIsNotUpdatedWhenAMemberKeepsItsIdentifiers() {
        let d = TestDependencies()
        insertChatFolders(d, memberAci: aci1, memberPhoneNumber: phone1, memberPni: pni1)

        d.mockDB.write { tx in
            _ = d.recipientMerger.applyMergeFromContactDiscovery(localIdentifiers: .forUnitTests, phoneNumber: phone1, pni: pni1, aci: aci1, tx: tx)
        }

        XCTAssertEqual(d.storageServiceManager.chatFolderIds, [])
    }

    func testChatFolderIsUpdatedWhenAMemberLosesAStalePni() {
        let d = TestDependencies()
        let folder = insertChatFolders(d, memberPhoneNumber: phone2, memberPni: pni1)

        // The PNI now belongs to another phone number.
        d.mockDB.write { tx in
            _ = d.recipientMerger.applyMergeFromContactDiscovery(localIdentifiers: .forUnitTests, phoneNumber: phone1, pni: pni1, aci: nil, tx: tx)
        }

        let member = d.mockDB.read { d.recipientStore.fetchRecipient(phoneNumber: phone2.stringValue, transaction: $0) }
        XCTAssertNil(member?.pni)
        XCTAssertEqual(d.storageServiceManager.chatFolderIds, [folder.chatFolderId])
    }

    private let aci1 = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a1")
    private let pni1 = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b1")
    private let phone1 = E164("+16505550101")!
    private let phone2 = E164("+16505550102")!

    /// Inserts a folder with a member, and another folder without it.
    @discardableResult
    private func insertChatFolders(
        _ d: TestDependencies,
        memberAci: Aci? = nil,
        memberPhoneNumber: E164?,
        memberPni: Pni?,
    ) -> ChatFolderRecord {
        return d.mockDB.write { tx in
            let member = try! SignalRecipient.insertRecord(aci: memberAci, phoneNumber: memberPhoneNumber, pni: memberPni, tx: tx)
            let folder = insertChatFolder(d, name: "Meow", position: 1, tx: tx)
            _ = insertChatFolder(d, name: "Purr", position: 2, tx: tx)
            d.chatFolderStore.setMembership(.included, chat: .contact(recipientRowId: member.id), folderRowId: folder.id, tx: tx)
            return folder
        }
    }

    private func insertChatFolder(_ d: TestDependencies, name: String, position: UInt32, tx: DBWriteTransaction) -> ChatFolderRecord {
        return d.chatFolderStore.insertCustomFolderRecord(
            chatFolderId: UUID(),
            name: name,
            position: position,
            showOnlyUnread: false,
            showMutedChats: true,
            includeAllIndividualChats: false,
            includeAllGroupChats: false,
            deletedAtTimestampMs: 0,
            tx: tx,
        )
    }

    func testStorageServiceMerges() throws {
        let aci1 = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a1")
        let aci2 = Aci.constantForTesting("00000000-0000-4000-8000-0000000000a2")
        let pni1 = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b1")
        let pni2 = Pni.constantForTesting("PNI:00000000-0000-4000-8000-0000000000b2")
        let phoneNumber1 = E164("+16505550101")!
        let phoneNumber2 = E164("+16505550102")!

        struct TestCase {
            let isPrimaryDevice: Bool
            let initialState: [(aci: Aci?, phoneNumber: E164?, pni: Pni?)]
            let mergeRequest: (aci: Aci?, phoneNumber: E164?, pni: Pni?)
            let finalState: [(aci: Aci?, phoneNumber: E164?, pni: Pni?, isResult: Bool)]
            let lineNumber: Int

            init(
                isPrimaryDevice: Bool,
                initialState: [(aci: Aci?, phoneNumber: E164?, pni: Pni?)],
                mergeRequest: (aci: Aci?, phoneNumber: E164?, pni: Pni?),
                finalState: [(aci: Aci?, phoneNumber: E164?, pni: Pni?, isResult: Bool)],
                lineNumber: Int = #line,
            ) {
                self.isPrimaryDevice = isPrimaryDevice
                self.initialState = initialState
                self.mergeRequest = mergeRequest
                self.finalState = finalState
                self.lineNumber = lineNumber
            }
        }

        let testCases: [TestCase] = [
            // If we know the ACI/PNI, we can add the phone number.
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, nil, pni1)],
                mergeRequest: (nil, phoneNumber1, pni1),
                finalState: [(aci1, phoneNumber1, pni1, true)],
            ),
            // If we're linking a phone number/PNI across recipients, the phone number has precedence.
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, nil, pni1), (aci2, phoneNumber1, nil)],
                mergeRequest: (nil, phoneNumber1, pni1),
                finalState: [(aci1, nil, nil, false), (aci2, phoneNumber1, pni1, true)],
            ),
            // If we're trying to re-associate on a primary, that's not allowed/ignored.
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, phoneNumber1, pni1)],
                mergeRequest: (nil, phoneNumber1, pni2),
                finalState: [(aci1, phoneNumber1, pni1, true)],
            ),
            TestCase(
                isPrimaryDevice: false,
                initialState: [(aci1, phoneNumber1, pni1)],
                mergeRequest: (nil, phoneNumber1, pni2),
                finalState: [(aci1, phoneNumber1, pni2, true)],
            ),
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, phoneNumber1, pni1)],
                mergeRequest: (nil, phoneNumber2, pni1),
                finalState: [(aci1, phoneNumber1, pni1, true)],
            ),
            TestCase(
                isPrimaryDevice: false,
                initialState: [(aci1, phoneNumber1, pni1)],
                mergeRequest: (nil, phoneNumber2, pni1),
                finalState: [(aci1, phoneNumber1, nil, false), (nil, phoneNumber2, pni1, true)],
            ),
            // If we learn the PNI but not the phone number, we should add the PNI.
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, phoneNumber1, nil)],
                mergeRequest: (aci1, nil, pni1),
                finalState: [(aci1, phoneNumber1, pni1, true)],
            ),
            // But not if we already know some other PNI for the phone number.
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, phoneNumber1, pni1)],
                mergeRequest: (aci1, nil, pni2),
                finalState: [(aci1, phoneNumber1, pni1, true)],
            ),
            // Unless we're on a linked device.
            TestCase(
                isPrimaryDevice: false,
                initialState: [(aci1, phoneNumber1, pni1)],
                mergeRequest: (aci1, nil, pni2),
                finalState: [(aci1, phoneNumber1, pni2, true)],
            ),
            // But we can if we don't know a phone number.
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, nil, pni1)],
                mergeRequest: (aci1, nil, pni2),
                finalState: [(aci1, nil, pni2, true)],
            ),
            // If we get an ACI/PNI result, we should infer the phone number.
            TestCase(
                isPrimaryDevice: true,
                initialState: [(aci1, phoneNumber2, pni2), (nil, phoneNumber1, pni1)],
                mergeRequest: (aci1, nil, pni1),
                finalState: [(aci1, phoneNumber1, pni1, true)],
            ),
        ]

        for testCase in testCases {
            Logger.verbose("Starting test on line \(testCase.lineNumber)")
            defer { Logger.flush() }
            let d = TestDependencies()
            let mergedRecipient = d.mockDB.write { tx in
                for initialState in testCase.initialState {
                    _ = try! SignalRecipient.insertRecord(
                        aci: initialState.aci,
                        phoneNumber: initialState.phoneNumber,
                        pni: initialState.pni,
                        tx: tx,
                    )
                }
                return d.recipientMerger.applyMergeFromStorageService(
                    localIdentifiers: .forUnitTests,
                    isPrimaryDevice: testCase.isPrimaryDevice,
                    serviceIds: AtLeastOneServiceId(aci: testCase.mergeRequest.aci, pni: testCase.mergeRequest.pni)!,
                    phoneNumber: testCase.mergeRequest.phoneNumber,
                    tx: tx,
                )
            }

            var recipientTable = [SignalRecipient.RowId: SignalRecipient]()
            d.mockDB.read { tx in
                d.recipientStore.enumerateAll(tx: tx) {
                    recipientTable[$0.id] = $0
                }
            }

            // Make sure all the recipients have been updated properly.
            for (idx, finalState) in testCase.finalState.enumerated() {
                let recipient = try XCTUnwrap(recipientTable.removeValue(forKey: .constantForTesting(Int64(idx + 1))))
                XCTAssertEqual(recipient.phoneNumber?.stringValue, finalState.phoneNumber?.stringValue)
                XCTAssertEqual(recipient.pni, finalState.pni)
                XCTAssertEqual(recipient.aci, finalState.aci)
                if finalState.isResult {
                    XCTAssertEqual(mergedRecipient.uniqueId, recipient.uniqueId)
                }
            }
            XCTAssert(recipientTable.isEmpty)
        }
    }
}

struct RecipientStatusMergeApplierTest {
    struct TestCase {
        let sourceStatus: SignalRecipient.Status
        let targetStatus: SignalRecipient.Status
        let expectedStatus: SignalRecipient.Status
        let expectedBlockedAt: BlockedTimestamp
    }

    @Test(arguments: [
        TestCase(sourceStatus: .unspecified, targetStatus: .unspecified, expectedStatus: .unspecified, expectedBlockedAt: .unspecified),
        TestCase(sourceStatus: .unspecified, targetStatus: .whitelisted, expectedStatus: .whitelisted, expectedBlockedAt: .unspecified),
        TestCase(sourceStatus: .unspecified, targetStatus: .blocked, expectedStatus: .blocked, expectedBlockedAt: BlockedTimestamp(clamping: 2000)),
        TestCase(sourceStatus: .whitelisted, targetStatus: .unspecified, expectedStatus: .whitelisted, expectedBlockedAt: .unspecified),
        TestCase(sourceStatus: .whitelisted, targetStatus: .whitelisted, expectedStatus: .whitelisted, expectedBlockedAt: .unspecified),
        TestCase(sourceStatus: .whitelisted, targetStatus: .blocked, expectedStatus: .blocked, expectedBlockedAt: BlockedTimestamp(clamping: 2000)),
        TestCase(sourceStatus: .blocked, targetStatus: .unspecified, expectedStatus: .blocked, expectedBlockedAt: BlockedTimestamp(clamping: 1000)),
        TestCase(sourceStatus: .blocked, targetStatus: .whitelisted, expectedStatus: .blocked, expectedBlockedAt: BlockedTimestamp(clamping: 1000)),
        TestCase(sourceStatus: .blocked, targetStatus: .blocked, expectedStatus: .blocked, expectedBlockedAt: BlockedTimestamp(clamping: 2000)),
    ])
    func testRecipientStatusMerge(testCase: TestCase) throws {
        let db = InMemoryDB()
        let sourceRecipient = try db.write { tx in
            return try SignalRecipient.insertRecord(
                status: testCase.sourceStatus,
                blockedAt: testCase.sourceStatus == .blocked ? BlockedTimestamp(clamping: 1000) : .unspecified,
                tx: tx,
            )
        }
        var targetRecipient = try db.write { tx in
            return try SignalRecipient.insertRecord(
                status: testCase.targetStatus,
                blockedAt: testCase.targetStatus == .blocked ? BlockedTimestamp(clamping: 2000) : .unspecified,
                tx: tx,
            )
        }

        db.write { tx in
            RecipientStatusMergeApplier().mergeRecipient(
                sourceRecipient,
                into: &targetRecipient,
                shouldUpdateStorageService: false,
                tx: tx,
            )
        }

        #expect(targetRecipient.status == testCase.expectedStatus)
        #expect(targetRecipient.blockedAt == testCase.expectedBlockedAt)
    }
}

struct ReactionMergeApplierTests {
    @Test
    func testReactionMerge() throws {
        let db = InMemoryDB()
        try db.write { tx in
            let sourceRecipient = try SignalRecipient.insertRecord(tx: tx)
            var targetRecipient = try SignalRecipient.insertRecord(tx: tx)
            let unrelatedRecipient = try SignalRecipient.insertRecord(tx: tx)

            let thread = TSGroupThread.forUnitTest(masterKey: try GroupSecretParams.generate().getMasterKey())
            try thread.insert(tx.database)

            let messageId1: Int64 = 1
            try tx.database.execute(
                sql: "INSERT INTO model_TSInteraction (id, recordType, uniqueId, uniqueThreadId, timestamp, receivedAtTimestamp) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [messageId1, SDSRecordType.incomingMessage.rawValue, UUID().uuidString, thread.uniqueId, 1234, 2345],
            )

            let messageId2: Int64 = 2
            try tx.database.execute(
                sql: "INSERT INTO model_TSInteraction (id, recordType, uniqueId, uniqueThreadId, timestamp, receivedAtTimestamp) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [messageId2, SDSRecordType.incomingMessage.rawValue, UUID().uuidString, thread.uniqueId, 1234, 2345],
            )

            let trivialReaction = ReactionRecord.insertRecord(
                messageId: messageId2,
                reactorId: sourceRecipient.id,
                threadId: thread.id.owsFailUnwrap("must exist"),
                emoji: "A",
                timestamp: 1234,
                isRead: nil,
                tx: tx,
            )
            let unrelatedReaction = ReactionRecord.insertRecord(
                messageId: messageId1,
                reactorId: unrelatedRecipient.id,
                threadId: thread.id.owsFailUnwrap("must exist"),
                emoji: "B",
                timestamp: 2345,
                isRead: nil,
                tx: tx,
            )
            _ = ReactionRecord.insertRecord(
                messageId: messageId1,
                reactorId: sourceRecipient.id,
                threadId: thread.id.owsFailUnwrap("must exist"),
                emoji: "C",
                timestamp: 3456,
                isRead: nil,
                tx: tx,
            )
            let targetReaction = ReactionRecord.insertRecord(
                messageId: messageId1,
                reactorId: targetRecipient.id,
                threadId: thread.id.owsFailUnwrap("must exist"),
                emoji: "D",
                timestamp: 4567,
                isRead: nil,
                tx: tx,
            )

            ReactionMergeApplier().mergeRecipient(
                sourceRecipient,
                into: &targetRecipient,
                shouldUpdateStorageService: false,
                tx: tx,
            )

            do {
                var records = try ReactionRecord.order(ReactionRecord.Columns.id.asc).fetchAll(tx.database)[...]
                do {
                    let record = records.removeFirst()
                    #expect(record.id == trivialReaction.id)
                    #expect(record.messageId == messageId2)
                    #expect(record.reactorId == targetRecipient.id)
                }
                do {
                    let record = records.removeFirst()
                    #expect(record.id == unrelatedReaction.id)
                    #expect(record.messageId == messageId1)
                    #expect(record.reactorId == unrelatedRecipient.id)
                }
                do {
                    let record = records.removeFirst()
                    #expect(record.id == targetReaction.id)
                    #expect(record.messageId == messageId1)
                    #expect(record.reactorId == targetRecipient.id)
                    #expect(record.emoji == "D")
                }
                #expect(records.isEmpty)
            }
        }
    }
}
