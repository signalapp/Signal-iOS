//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import XCTest

@testable import SignalServiceKit

final class IdentityKeyMismatchManagerTest: XCTestCase {
    private struct TestKVStore {
        private static let hasSuspectedIssueKey = "hasSuspectedIssue"

        private let db: any DB
        private let kvStore: NewKeyValueStore

        init(db: any DB) {
            self.db = db
            self.kvStore = NewKeyValueStore(collection: "LinkedDevicePniKeyManagerImpl")
        }

        func hasDecryptionError() -> Bool {
            return db.read { kvStore.fetchValue(Bool.self, forKey: Self.hasSuspectedIssueKey, tx: $0) ?? false }
        }
    }

    private var db: InMemoryDB!
    private var identityKeyCheckerMock: IdentityKeyCheckerMock!
    private var kvStore: TestKVStore!
    private var messageProcessorMock: MessageProcessorMock!
    private var registrationStateChangeManagerMock: MockRegistrationStateChangeManager!
    private var mockAccountsService: MockAccountsService!
    private var tsAccountManagerMock: MockTSAccountManager!

    private var identityKeyMismatchManager: IdentityKeyMismatchManagerImpl!

    private var isMarkedDeregistered: Bool = false

    override func setUp() {
        db = InMemoryDB()
        identityKeyCheckerMock = IdentityKeyCheckerMock()
        kvStore = TestKVStore(db: db)
        messageProcessorMock = MessageProcessorMock()
        mockAccountsService = MockAccountsService()
        registrationStateChangeManagerMock = .init()
        tsAccountManagerMock = .init()

        registrationStateChangeManagerMock.setIsDeregisteredOrDelinkedMock = { [weak self] isDeregistered in
            self?.isMarkedDeregistered = isDeregistered
        }

        tsAccountManagerMock.registrationStateMock = { .provisioned(.mock) }

        identityKeyMismatchManager = IdentityKeyMismatchManagerImpl(
            db: db,
            identityKeyChecker: identityKeyCheckerMock,
            messageProcessor: messageProcessorMock,
            registrationStateChangeManager: registrationStateChangeManagerMock,
            serviceProvider: MockServiceProvider(mockServices: [mockAccountsService!]),
            tsAccountManager: tsAccountManagerMock,
        )
    }

    override func tearDown() {
        owsPrecondition(mockAccountsService.getAccountIdentityMocks.get().isEmpty)
        super.tearDown()
    }

    private func runRunRun(recordIssue: Bool) async {
        if recordIssue {
            await db.awaitableWrite { tx in
                identityKeyMismatchManager.recordSuspectedIssueWithPniIdentityKey(tx: tx)
            }
        }
        try? await identityKeyMismatchManager.validateLocalPniIdentityKeyIfNecessary()
    }

    private func addGetAccountIdentityMock(forLocalIdentifiers localIdentifiers: LocalIdentifiers) {
        mockAccountsService.getAccountIdentityMocks.update {
            $0.append({
                return AccountIdentity(
                    aci: localIdentifiers.aci,
                    pni: localIdentifiers.pni,
                    e164: localIdentifiers.phoneNumber,
                    usernameHash: nil,
                    usernameLinkHandle: nil,
                )
            })
        }
    }

    func testDoesntRecordIfPrimaryDevice() async {
        messageProcessorMock.waitForFetchingAndProcessingMock = {}
        tsAccountManagerMock.registrationStateMock = { .registered(.mock) }

        await db.awaitableWrite { tx in
            return identityKeyMismatchManager.recordSuspectedIssueWithPniIdentityKey(tx: tx)
        }
        try? await identityKeyMismatchManager.validateLocalPniIdentityKeyIfNecessary()

        XCTAssertFalse(kvStore.hasDecryptionError())
    }

    func testUnlinkedIfDecryptionErrorAndMismatchedIdentityKey() async {
        let localIdentifiers = LocalIdentifiers.mock
        messageProcessorMock.waitForFetchingAndProcessingMock = {}
        addGetAccountIdentityMock(forLocalIdentifiers: localIdentifiers)
        tsAccountManagerMock.localIdentifiersMock = { localIdentifiers }
        var serverHasSameKeyResponses = [false]
        identityKeyCheckerMock.serverHasSameKeyAsLocalMock = { _, _ in serverHasSameKeyResponses.popFirst()! }

        await runRunRun(recordIssue: true)

        XCTAssertFalse(kvStore.hasDecryptionError())
        XCTAssertTrue(self.isMarkedDeregistered)
        XCTAssertEqual(serverHasSameKeyResponses, [])
    }

    func testNotUnlinkedIfIdentityKeyCheckingFails() async {
        let localIdentifiers = LocalIdentifiers.mock
        messageProcessorMock.waitForFetchingAndProcessingMock = {}
        addGetAccountIdentityMock(forLocalIdentifiers: localIdentifiers)
        tsAccountManagerMock.localIdentifiersMock = { localIdentifiers }
        var serverHasSameKeyResponses = [OWSGenericError("")]
        identityKeyCheckerMock.serverHasSameKeyAsLocalMock = { _, _ in throw serverHasSameKeyResponses.popFirst()! }

        await runRunRun(recordIssue: true)

        XCTAssertTrue(kvStore.hasDecryptionError())
        XCTAssertFalse(self.isMarkedDeregistered)
        XCTAssertTrue(serverHasSameKeyResponses.isEmpty)
    }

    func testNotUnlinkedIfIdentityKeyMatches() async {
        let localIdentifiers = LocalIdentifiers.mock
        messageProcessorMock.waitForFetchingAndProcessingMock = {}
        addGetAccountIdentityMock(forLocalIdentifiers: localIdentifiers)
        tsAccountManagerMock.localIdentifiersMock = { localIdentifiers }
        var serverHasSameKeyResponses = [true]
        identityKeyCheckerMock.serverHasSameKeyAsLocalMock = { _, _ in serverHasSameKeyResponses.popFirst()! }

        await runRunRun(recordIssue: true)

        XCTAssertFalse(kvStore.hasDecryptionError())
        XCTAssertFalse(self.isMarkedDeregistered)
        XCTAssertEqual(serverHasSameKeyResponses, [])
    }

    func testEarlyExitIfPrimary() async {
        messageProcessorMock.waitForFetchingAndProcessingMock = {}
        tsAccountManagerMock.registrationStateMock = { .registered(.mock) }

        // This will fail if it doesn't early-exit, due to missing mocks.
        await runRunRun(recordIssue: false)

        XCTAssertFalse(kvStore.hasDecryptionError())
        XCTAssertFalse(self.isMarkedDeregistered)
    }

    func testEarlyExitIfNoError() async {
        messageProcessorMock.waitForFetchingAndProcessingMock = {}

        // This will fail if it doesn't early-exit, due to missing mocks.
        await runRunRun(recordIssue: false)

        XCTAssertFalse(kvStore.hasDecryptionError())
        XCTAssertFalse(self.isMarkedDeregistered)
    }

    /// It's important that we don't check for the decryption error until
    /// *after* the message queue is cleared, because that's where we'll
    /// register the error.
    func testChecksForDecryptionErrorAfterClearingQueue() async {
        messageProcessorMock.waitForFetchingAndProcessingMock = { [db, identityKeyMismatchManager] in
            await db!.awaitableWrite { tx in
                identityKeyMismatchManager!.recordSuspectedIssueWithPniIdentityKey(tx: tx)
            }
        }
        let localIdentifiers = LocalIdentifiers.mock
        addGetAccountIdentityMock(forLocalIdentifiers: localIdentifiers)
        tsAccountManagerMock.localIdentifiersMock = { localIdentifiers }
        var serverHasSameKeyResponses = [false]
        identityKeyCheckerMock.serverHasSameKeyAsLocalMock = { _, _ in serverHasSameKeyResponses.popFirst()! }

        await runRunRun(recordIssue: false)

        // Expect an unlink
        XCTAssertFalse(kvStore.hasDecryptionError())
        XCTAssertTrue(self.isMarkedDeregistered)
        XCTAssertEqual(serverHasSameKeyResponses, [])
    }
}

// MARK: - Mocks

private extension LocalIdentifiers {
    static let mock: LocalIdentifiers = .forUnitTests
}

private class MessageProcessorMock: IdentityKeyMismatchManagerImpl.Shims.MessageProcessor {
    var waitForFetchingAndProcessingMock: (() async throws(CancellationError) -> Void)!

    func waitForFetchingAndProcessing() async throws(CancellationError) {
        try await waitForFetchingAndProcessingMock!()
    }
}

private class IdentityKeyCheckerMock: IdentityKeyChecker {
    var serverHasSameKeyAsLocalMock: ((_ identity: OWSIdentity, _ localIdentifier: ServiceId) async throws -> Bool)!

    func serverHasSameKeyAsLocal(for identity: OWSIdentity, localIdentifier: ServiceId) async throws -> Bool {
        return try await serverHasSameKeyAsLocalMock!(identity, localIdentifier)
    }
}
