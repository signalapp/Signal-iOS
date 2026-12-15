//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import XCTest
@testable import SignalServiceKit

final class PreKeyTaskTests: XCTestCase {

    private var mockAciProtocolStore: SignalProtocolStore!
    private var mockDateProvider: PreKeyTaskManager.Mocks.DateProvider!
    private var mockDb: InMemoryDB!
    private var mockIdentityKeyMismatchManager: PreKeyTaskManager.Mocks.IdentityKeyMismatchManager!
    private var mockIdentityManager: MockIdentityManager!
    private var mockKeysService: MockKeysService!
    private var mockPniProtocolStore: SignalProtocolStore!
    private var mockPreKeyStore: SignalServiceKit.PreKeyStore!
    private var mockProtocolStoreManager: SignalProtocolStoreManager!

    private var taskManager: PreKeyTaskManager!

    override func setUp() {
        super.setUp()

        let recipientStore = RecipientStore()
        let recipientFetcher = RecipientFetcher(
            recipientStore: recipientStore,
            searchableNameIndexer: MockSearchableNameIndexer(),
        )
        let recipientIdFinder = RecipientIdFinder(
            recipientStore: recipientStore,
            recipientFetcher: recipientFetcher,
        )
        mockIdentityManager = .init(recipientIdFinder: recipientIdFinder)
        mockIdentityKeyMismatchManager = .init()
        mockDateProvider = .init()
        mockDb = InMemoryDB()
        mockKeysService = MockKeysService()
        let sessionStore = SignalServiceKit.SessionStore()

        mockPreKeyStore = PreKeyStore()
        mockAciProtocolStore = .build(
            dateProvider: mockDateProvider.targetDate,
            identity: .aci,
            preKeyStore: mockPreKeyStore,
            recipientIdFinder: recipientIdFinder,
            sessionStore: sessionStore,
        )
        mockPniProtocolStore = .build(
            dateProvider: mockDateProvider.targetDate,
            identity: .pni,
            preKeyStore: mockPreKeyStore,
            recipientIdFinder: recipientIdFinder,
            sessionStore: sessionStore,
        )
        mockProtocolStoreManager = SignalProtocolStoreManager(
            aciProtocolStore: mockAciProtocolStore,
            pniProtocolStore: mockPniProtocolStore,
            preKeyStore: mockPreKeyStore,
            sessionStore: sessionStore,
        )

        taskManager = PreKeyTaskManager(
            dateProvider: mockDateProvider.targetDate,
            db: mockDb,
            identityKeyMismatchManager: mockIdentityKeyMismatchManager,
            identityManager: mockIdentityManager,
            messageWaiter: MockMessageWaiter(),
            protocolStoreManager: mockProtocolStoreManager,
            remoteConfigProvider: MockRemoteConfigProvider(),
            serviceProvider: MockServiceProvider(mockServices: [mockKeysService!]),
        )
    }

    override func tearDown() {
        XCTAssert(mockKeysService.getPreKeyCountMocks.get().isEmpty)
        XCTAssert(mockKeysService.setOneTimeEcPreKeysMocks.get().isEmpty)
        XCTAssert(mockKeysService.setOneTimeKemPreKeysMocks.get().isEmpty)
        XCTAssert(mockKeysService.setSignedEcPreKeyMocks.get().isEmpty)
        XCTAssert(mockKeysService.setLastResortKemPreKeyMocks.get().isEmpty)
        super.tearDown()
    }

    private func aciPreKeyCount() -> Int {
        return mockDb.read { tx in
            return try! mockPreKeyStore.aciStore.fetchCount(in: .oneTime, isOneTime: true, tx: tx)
        }
    }

    private func aciSignedPreKeyCount() -> Int {
        return mockDb.read { tx in
            return try! mockPreKeyStore.aciStore.fetchCount(in: .signed, isOneTime: false, tx: tx)
        }
    }

    private func aciKyberOneTimePreKeyCount() -> Int {
        return mockDb.read { tx in
            return try! mockPreKeyStore.aciStore.fetchCount(in: .kyber, isOneTime: true, tx: tx)
        }
    }

    private func aciKyberLastResortPreKeyCount() -> Int {
        return mockDb.read { tx in
            return try! mockPreKeyStore.aciStore.fetchCount(in: .kyber, isOneTime: false, tx: tx)
        }
    }

    func testCreateAll() async throws {
        mockIdentityManager.identityKeyPairs[.aci] = IdentityKeyPair.generate()
        var signedEcPreKeyCount = 0
        mockKeysService.addSetSignedEcPreKeyMock({ _, _ in signedEcPreKeyCount += 1 })
        var lastResortKemPreKeyCount = 0
        mockKeysService.addSetLastResortKemPreKeyMock({ _, _ in lastResortKemPreKeyCount += 1 })
        var oneTimeEcPreKeyCount = 0
        mockKeysService.addSetOneTimeEcPreKeysMock({ _, preKeys in oneTimeEcPreKeyCount += preKeys.count })
        var oneTimeKemPreKeyCount = 0
        mockKeysService.addSetOneTimeKemPreKeysMock({ _, preKeys in oneTimeKemPreKeyCount += preKeys.count })

        _ = try await taskManager.refresh(identity: .aci, targets: .all, force: true)

        // Validate
        XCTAssertEqual(signedEcPreKeyCount, 1)
        XCTAssertEqual(lastResortKemPreKeyCount, 1)
        XCTAssertEqual(oneTimeEcPreKeyCount, 100)
        XCTAssertEqual(oneTimeKemPreKeyCount, 100)
    }

    func testCreateSignedEcPreKey() async throws {
        mockIdentityManager.identityKeyPairs[.aci] = IdentityKeyPair.generate()
        var signedEcPreKeyCount = 0
        mockKeysService.addSetSignedEcPreKeyMock({ _, _ in signedEcPreKeyCount += 1 })
        mockKeysService.addSetSignedEcPreKeyMock({ _, _ in signedEcPreKeyCount += 1 })
        mockKeysService.addSetSignedEcPreKeyMock({ _, _ in signedEcPreKeyCount += 1 })

        // Refreshing should generate a new key.
        XCTAssertEqual(aciSignedPreKeyCount(), 0)
        _ = try await taskManager.refresh(identity: .aci, targets: .signedPreKey, force: false)
        XCTAssertEqual(signedEcPreKeyCount, 1)
        XCTAssertEqual(aciSignedPreKeyCount(), 1)

        // Refreshing again should not.
        _ = try await taskManager.refresh(identity: .aci, targets: .signedPreKey, force: false)
        XCTAssertEqual(signedEcPreKeyCount, 1)
        XCTAssertEqual(aciSignedPreKeyCount(), 1)

        // Forcing should generate.
        _ = try await taskManager.refresh(identity: .aci, targets: .signedPreKey, force: true)
        XCTAssertEqual(signedEcPreKeyCount, 2)
        XCTAssertEqual(aciSignedPreKeyCount(), 2)

        // Moving into the future should also generate.
        mockDateProvider.currentDate = Date(timeIntervalSinceNow: 30 * .day)
        _ = try await taskManager.refresh(identity: .aci, targets: .signedPreKey, force: false)
        XCTAssertEqual(signedEcPreKeyCount, 3)
        XCTAssertEqual(aciSignedPreKeyCount(), 3)

        XCTAssertEqual(aciPreKeyCount(), 0)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 0)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 0)
    }

    func testCreateLastResortKemPreKey() async throws {
        mockIdentityManager.identityKeyPairs[.aci] = IdentityKeyPair.generate()
        var lastResortKemPreKeyCount = 0
        mockKeysService.addSetLastResortKemPreKeyMock({ _, _ in lastResortKemPreKeyCount += 1 })
        mockKeysService.addSetLastResortKemPreKeyMock({ _, _ in lastResortKemPreKeyCount += 1 })
        mockKeysService.addSetLastResortKemPreKeyMock({ _, _ in lastResortKemPreKeyCount += 1 })

        // Refreshing should generate a new key.
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 0)
        _ = try await taskManager.refresh(identity: .aci, targets: .lastResortPqPreKey, force: false)
        XCTAssertEqual(lastResortKemPreKeyCount, 1)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 1)

        // Refreshing again should not.
        _ = try await taskManager.refresh(identity: .aci, targets: .lastResortPqPreKey, force: false)
        XCTAssertEqual(lastResortKemPreKeyCount, 1)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 1)

        // Forcing should generate.
        _ = try await taskManager.refresh(identity: .aci, targets: .lastResortPqPreKey, force: true)
        XCTAssertEqual(lastResortKemPreKeyCount, 2)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 2)

        // Moving into the future should also generate.
        mockDateProvider.currentDate = Date(timeIntervalSinceNow: 30 * .day)
        _ = try await taskManager.refresh(identity: .aci, targets: .lastResortPqPreKey, force: false)
        XCTAssertEqual(lastResortKemPreKeyCount, 3)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 3)

        XCTAssertEqual(aciPreKeyCount(), 0)
        XCTAssertEqual(aciSignedPreKeyCount(), 0)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 0)
    }

    func testCreateOneTimeEcPreKeys() async throws {
        mockIdentityManager.identityKeyPairs[.aci] = IdentityKeyPair.generate()
        var oneTimeEcPreKeyCount = 0
        mockKeysService.addSetOneTimeEcPreKeysMock({ _, preKeys in oneTimeEcPreKeyCount += preKeys.count })
        mockKeysService.addSetOneTimeEcPreKeysMock({ _, preKeys in oneTimeEcPreKeyCount += preKeys.count })
        mockKeysService.addSetOneTimeEcPreKeysMock({ _, preKeys in oneTimeEcPreKeyCount += preKeys.count })

        // Refreshing should generate new keys.
        XCTAssertEqual(aciPreKeyCount(), 0)
        mockKeysService.addGetPreKeyCountMock({ PreKeyCounts(aciEcPreKeyCount: 0, aciKemPreKeyCount: 0, pniEcPreKeyCount: 0, pniKemPreKeyCount: 0) })
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePreKey, force: false)
        XCTAssertEqual(oneTimeEcPreKeyCount, 100)
        XCTAssertEqual(aciPreKeyCount(), 100)

        // Refreshing again should not.
        mockKeysService.addGetPreKeyCountMock({ PreKeyCounts(aciEcPreKeyCount: 100, aciKemPreKeyCount: 0, pniEcPreKeyCount: 0, pniKemPreKeyCount: 0) })
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePreKey, force: false)
        XCTAssertEqual(oneTimeEcPreKeyCount, 100)
        XCTAssertEqual(aciPreKeyCount(), 100)

        // Forcing should generate.
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePreKey, force: true)
        XCTAssertEqual(oneTimeEcPreKeyCount, 200)
        XCTAssertEqual(aciPreKeyCount(), 200)

        // Depleting keys should generate.
        mockKeysService.addGetPreKeyCountMock({ PreKeyCounts(aciEcPreKeyCount: 5, aciKemPreKeyCount: 0, pniEcPreKeyCount: 0, pniKemPreKeyCount: 0) })
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePreKey, force: false)
        XCTAssertEqual(oneTimeEcPreKeyCount, 300)
        XCTAssertEqual(aciPreKeyCount(), 300)

        XCTAssertEqual(aciSignedPreKeyCount(), 0)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 0)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 0)
    }

    func testCreateOneTimeKemPreKeys() async throws {
        mockIdentityManager.identityKeyPairs[.aci] = IdentityKeyPair.generate()
        var oneTimeKemPreKeyCount = 0
        mockKeysService.addSetOneTimeKemPreKeysMock({ _, preKeys in oneTimeKemPreKeyCount += preKeys.count })
        mockKeysService.addSetOneTimeKemPreKeysMock({ _, preKeys in oneTimeKemPreKeyCount += preKeys.count })
        mockKeysService.addSetOneTimeKemPreKeysMock({ _, preKeys in oneTimeKemPreKeyCount += preKeys.count })

        // Refreshing should generate new keys.
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 0)
        mockKeysService.addGetPreKeyCountMock({ PreKeyCounts(aciEcPreKeyCount: 0, aciKemPreKeyCount: 0, pniEcPreKeyCount: 0, pniKemPreKeyCount: 0) })
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePqPreKey, force: false)
        XCTAssertEqual(oneTimeKemPreKeyCount, 100)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 100)

        // Refreshing again should not.
        mockKeysService.addGetPreKeyCountMock({ PreKeyCounts(aciEcPreKeyCount: 0, aciKemPreKeyCount: 100, pniEcPreKeyCount: 0, pniKemPreKeyCount: 0) })
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePqPreKey, force: false)
        XCTAssertEqual(oneTimeKemPreKeyCount, 100)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 100)

        // Forcing should generate.
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePqPreKey, force: true)
        XCTAssertEqual(oneTimeKemPreKeyCount, 200)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 200)

        // Depleting keys should generate.
        mockKeysService.addGetPreKeyCountMock({ PreKeyCounts(aciEcPreKeyCount: 0, aciKemPreKeyCount: 5, pniEcPreKeyCount: 0, pniKemPreKeyCount: 0) })
        _ = try await taskManager.refresh(identity: .aci, targets: .oneTimePqPreKey, force: false)
        XCTAssertEqual(oneTimeKemPreKeyCount, 300)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 300)

        XCTAssertEqual(aciPreKeyCount(), 0)
        XCTAssertEqual(aciSignedPreKeyCount(), 0)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 0)
    }

    func testNoIdentityKey() async throws {
        do {
            try await taskManager.refresh(identity: .aci, targets: .all)
            XCTFail("must fail")
        } catch PreKeyTaskManager.Error.noIdentityKey {
            // OK
        }
    }

    func test422WhileSettingKeysReportsSuspectedPniIdentityKeyIssue() async {
        mockIdentityManager.identityKeyPairs[.pni] = IdentityKeyPair.generate()
        mockKeysService.addSetSignedEcPreKeyMock({ _, _ in throw SignalError.networkProtocolError("") })
        var didValidateIdentityKey = false
        mockIdentityKeyMismatchManager.validateIdentityKeyMock = { _ in
            didValidateIdentityKey = true
        }

        _ = try? await taskManager.refresh(identity: .pni, targets: .all, force: true)

        // Validate
        XCTAssertTrue(didValidateIdentityKey)
    }

    func testNoRotationImmediatelyAfterRegistration() async throws {
        let identityKey = IdentityKeyPair.generate()
        XCTAssertEqual(aciSignedPreKeyCount(), 0)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 0)
        await mockDb.awaitableWrite { tx in
            taskManager.persistFromRegistration(
                forIdentity: .aci,
                ecSignedPreKey: SignedPreKeyStoreImpl.generateSignedPreKey(
                    keyId: PreKeyId.random(),
                    signedBy: identityKey.privateKey,
                ),
                kemLastResortPreKey: KyberPreKeyStoreImpl.generatePreKeyRecord(
                    keyId: PreKeyId.random(),
                    now: mockDateProvider.targetDate(),
                    signedBy: identityKey.privateKey,
                ),
                tx: tx,
            )
        }
        XCTAssertEqual(aciSignedPreKeyCount(), 1)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 1)
        try await taskManager.refresh(identity: .aci, targets: [.signedPreKey, .lastResortPqPreKey], force: false)
    }

    func testCullPreKeys() async throws {
        mockIdentityManager.identityKeyPairs[.aci] = IdentityKeyPair.generate()
        mockKeysService.addSetSignedEcPreKeyMock({ _, _ in })
        mockKeysService.addSetSignedEcPreKeyMock({ _, _ in })
        mockKeysService.addSetLastResortKemPreKeyMock({ _, _ in })
        mockKeysService.addSetLastResortKemPreKeyMock({ _, _ in })
        mockKeysService.addSetOneTimeEcPreKeysMock({ _, _ in })
        mockKeysService.addSetOneTimeEcPreKeysMock({ _, _ in })
        mockKeysService.addSetOneTimeKemPreKeysMock({ _, _ in })
        mockKeysService.addSetOneTimeKemPreKeysMock({ _, _ in })

        _ = try await taskManager.refresh(identity: .aci, targets: .all, force: true)
        _ = try await taskManager.refresh(identity: .aci, targets: .all, force: true)

        XCTAssertEqual(aciPreKeyCount(), 200)
        XCTAssertEqual(aciSignedPreKeyCount(), 2)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 200)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 2)

        // Nothing can be culled until time advances.
        try await taskManager.cullPreKeys()

        XCTAssertEqual(aciPreKeyCount(), 200)
        XCTAssertEqual(aciSignedPreKeyCount(), 2)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 200)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 2)

        // The active key can't ever be removed, no matter what time it is.
        mockDateProvider.currentDate = .distantFuture
        try await taskManager.cullPreKeys()

        XCTAssertEqual(aciPreKeyCount(), 100)
        XCTAssertEqual(aciSignedPreKeyCount(), 1)
        XCTAssertEqual(aciKyberOneTimePreKeyCount(), 100)
        XCTAssertEqual(aciKyberLastResortPreKeyCount(), 1)
    }
}
