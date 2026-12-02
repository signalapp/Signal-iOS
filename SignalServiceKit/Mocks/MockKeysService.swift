//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

#if TESTABLE_BUILD

final class MockKeysService: AuthKeysService {

    typealias GetPreKeyCountMock = () async throws -> PreKeyCounts
    let getPreKeyCountMocks = AtomicValue<[GetPreKeyCountMock]>([], lock: UnfairLock())
    func addGetPreKeyCountMock(_ mock: @escaping GetPreKeyCountMock) {
        getPreKeyCountMocks.update(block: { $0.append(mock) })
    }

    func getPreKeyCount() async throws -> PreKeyCounts {
        return try await getPreKeyCountMocks.update(block: { $0.removeFirst() })()
    }

    typealias GetPreKeysMock = (_ target: ServiceId, _ device: DeviceSpecifier) async throws -> (IdentityKey, [LibSignalClient.PreKeyBundle])
    let getPreKeysMocks = AtomicValue<[GetPreKeysMock]>([], lock: UnfairLock())
    func addGetPreKeysMock(_ mock: @escaping GetPreKeysMock) {
        getPreKeysMocks.update(block: { $0.append(mock) })
    }

    func getPreKeys(for target: ServiceId, device: DeviceSpecifier) async throws -> (IdentityKey, [LibSignalClient.PreKeyBundle]) {
        return try await getPreKeysMocks.update(block: { $0.removeFirst() })(target, device)
    }

    typealias SetOneTimeEcPreKeysMock = (_ identity: ServiceIdKind, _ preKeys: [PublicEcPreKey]) async throws -> Void
    let setOneTimeEcPreKeysMocks = AtomicValue<[SetOneTimeEcPreKeysMock]>([], lock: UnfairLock())
    func addSetOneTimeEcPreKeysMock(_ mock: @escaping SetOneTimeEcPreKeysMock) {
        setOneTimeEcPreKeysMocks.update(block: { $0.append(mock) })
    }

    func setOneTimeEcPreKeys(identity: ServiceIdKind, preKeys: [PublicEcPreKey]) async throws {
        return try await setOneTimeEcPreKeysMocks.update(block: { $0.removeFirst() })(identity, preKeys)
    }

    typealias SetOneTimeKemPreKeysMock = (_ identity: ServiceIdKind, _ preKeys: [PublicKemPreKey]) async throws -> Void
    let setOneTimeKemPreKeysMocks = AtomicValue<[SetOneTimeKemPreKeysMock]>([], lock: UnfairLock())
    func addSetOneTimeKemPreKeysMock(_ mock: @escaping SetOneTimeKemPreKeysMock) {
        setOneTimeKemPreKeysMocks.update(block: { $0.append(mock) })
    }

    func setOneTimeKemPreKeys(identity: ServiceIdKind, preKeys: [PublicKemPreKey]) async throws {
        return try await setOneTimeKemPreKeysMocks.update(block: { $0.removeFirst() })(identity, preKeys)
    }

    typealias SetSignedEcPreKeyMock = (_ identity: ServiceIdKind, _ preKey: PublicSignedEcPreKey) async throws -> Void
    let setSignedEcPreKeyMocks = AtomicValue<[SetSignedEcPreKeyMock]>([], lock: UnfairLock())
    func addSetSignedEcPreKeyMock(_ mock: @escaping SetSignedEcPreKeyMock) {
        setSignedEcPreKeyMocks.update(block: { $0.append(mock) })
    }

    func setSignedEcPreKey(identity: ServiceIdKind, preKey: PublicSignedEcPreKey) async throws {
        return try await setSignedEcPreKeyMocks.update(block: { $0.removeFirst() })(identity, preKey)
    }

    typealias SetLastResortKemPreKeyMock = (_ identity: ServiceIdKind, _ preKey: PublicKemPreKey) async throws -> Void
    let setLastResortKemPreKeyMocks = AtomicValue<[SetLastResortKemPreKeyMock]>([], lock: UnfairLock())
    func addSetLastResortKemPreKeyMock(_ mock: @escaping SetLastResortKemPreKeyMock) {
        setLastResortKemPreKeyMocks.update(block: { $0.append(mock) })
    }

    func setLastResortKemPreKey(identity: ServiceIdKind, preKey: PublicKemPreKey) async throws {
        return try await setLastResortKemPreKeyMocks.update(block: { $0.removeFirst() })(identity, preKey)
    }
}

#endif
