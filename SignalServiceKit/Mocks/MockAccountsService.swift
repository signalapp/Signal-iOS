//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

#if TESTABLE_BUILD

final class MockAccountsService: AuthAccountsService {
    typealias GetAccountIdentityMock = () async throws -> AccountIdentity

    let getAccountIdentityMocks = AtomicValue([GetAccountIdentityMock](), lock: .init())

    func getAccountIdentity() async throws -> AccountIdentity {
        return try await getAccountIdentityMocks.update(block: { $0.removeFirst() })()
    }

    func setZkCredentialKey() async throws -> (LibSignalClient.ZkCredentialKeyPair, LibSignalClient.ZkCredentialKeyRotationId) {
        owsFail("not implemented")
    }

    func deleteAccount() async throws {
        owsFail("not implemented")
    }

    func setRegistrationLock(_ svrKey: SvrKey) async throws {
        owsFail("not implemented")
    }

    func clearRegistrationLock() async throws {
        owsFail("not implemented")
    }

    func setRegistrationRecoveryPassword(_ svrKey: SvrKey) async throws {
        owsFail("not implemented")
    }

    func setDiscoverableByPhoneNumber(_ discoverable: Bool) async throws {
        owsFail("not implemented")
    }

    func generateTotpKey() async throws -> PendingTotpKey {
        owsFail("not implemented")
    }

    func confirmTotpKey(oneTimePassword: Int, metadata: MfaMetadata, svrKey: SvrKey) async throws -> Int {
        owsFail("not implemented")
    }

    func startWebAuthnRegistration() async throws -> WebAuthnCreateParameters {
        owsFail("not implemented")
    }

    func finishWebAuthnRegistration(attestationObject: Data, collectedClientDataJson: String, metadata: MfaMetadata, svrKey: SvrKey) async throws -> Int {
        owsFail("not implemented")
    }

    func startMfaVerification() async throws -> StartMfaVerificationResponse {
        owsFail("not implemented")
    }

    func finishMfaVerification(_ credential: MfaVerificationCredential) async throws {
        owsFail("not implemented")
    }

    func listMfaKeys(svrKey: SvrKey) async throws -> [ConfirmedMfaKey] {
        owsFail("not implemented")
    }

    func setMfaKeyMetadata(for keyId: Int, metadata: MfaMetadata, svrKey: SvrKey) async throws {
        owsFail("not implemented")
    }

    func removeMfaKey(id keyId: Int) async throws {
        owsFail("not implemented")
    }

    typealias GetAccountEntitlementsMock = () async throws -> AccountEntitlements
    let getAccountEntitlementsMocks = AtomicValue([GetAccountEntitlementsMock](), lock: .init())

    func getAccountEntitlements() async throws -> AccountEntitlements {
        return try await getAccountEntitlementsMocks.update(block: { $0.removeFirst() })()
    }

    typealias GetAccountCapabilitiesMock = () async throws -> Set<DeviceCapability>
    let getAccountCapabilitiesMocks = AtomicValue([GetAccountCapabilitiesMock](), lock: .init())

    func getAccountCapabilities() async throws -> Set<DeviceCapability> {
        return try await getAccountCapabilitiesMocks.update(block: { $0.removeFirst() })()
    }

    func answerChallenge(_ token: String, answer: ChallengeAnswer) async throws -> Bool {
        owsFail("not implemented")
    }
}

#endif
