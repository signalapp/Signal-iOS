//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

@testable import SignalServiceKit

//
//
// MARK: - Mocks

//
//
extension PreKeyTaskManager {
    enum Mocks {
        typealias DateProvider = _PreKeyTaskManager_DateProviderMock
        typealias IdentityKeyMismatchManager = _PreKeyTaskManager_IdentityKeyMismatchManagerMock
    }
}

class _PreKeyTaskManager_IdentityKeyMismatchManagerMock: IdentityKeyMismatchManager {
    func recordSuspectedIssueWithPniIdentityKey(tx: DBWriteTransaction) {
    }

    func validateLocalPniIdentityKeyIfNecessary() async throws {
    }

    var validateIdentityKeyMock: ((_ identity: OWSIdentity) async throws -> Void)!
    func validateIdentityKey(for identity: OWSIdentity) async throws {
        try await validateIdentityKeyMock!(identity)
    }
}

class _PreKeyTaskManager_DateProviderMock {
    var currentDate: Date = Date()
    func targetDate() -> Date { return currentDate }
}
