//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import GRDB
public import LibSignalClient

private extension OWSVerificationState {
    var protoState: SSKProtoVerifiedState {
        switch self {
        case .default, .defaultAcknowledged:
            return .default
        case .verified:
            return .verified
        case .noLongerVerified:
            return .unverified
        }
    }
}

public enum VerificationState: Equatable {
    case verified
    case noLongerVerified
    case implicit(isAcknowledged: Bool)

    public init(_ verificationState: OWSVerificationState) {
        switch verificationState {
        case .default:
            self = .implicit(isAcknowledged: false)
        case .defaultAcknowledged:
            self = .implicit(isAcknowledged: true)
        case .verified:
            self = .verified
        case .noLongerVerified:
            self = .noLongerVerified
        }
    }

    var rawValue: OWSVerificationState {
        switch self {
        case .implicit(isAcknowledged: false):
            return .default
        case .implicit(isAcknowledged: true):
            return .defaultAcknowledged
        case .verified:
            return .verified
        case .noLongerVerified:
            return .noLongerVerified
        }
    }
}

/// Record for a recipient's identity key and associated fields used to make trust decisions.
public struct OWSRecipientIdentity: Codable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "model_OWSRecipientIdentity"
    public static let databaseDateEncodingStrategy = DatabaseDateEncodingStrategy.timeIntervalSince1970
    public static let databaseDateDecodingStrategy = DatabaseDateDecodingStrategy.timeIntervalSince1970

    public typealias RowId = RowIdType<OWSRecipientIdentity>

    public private(set) var id: RowId?
    public let uniqueId: String
    public private(set) var identityKey: Data
    public private(set) var createdAt: Date
    public private(set) var isFirstKnownKey: Bool

    public private(set) var verificationState: OWSVerificationState

    /// The identity key of the last message received from this recipient, or
    /// `nil` if it's the same as `identityKey`.
    private var lastReceivedIdentityKeyIfDifferent: Data?

    /// The identity key of the last message received from this recipient.
    /// Usually `identityKey`, but may be a retired key.
    public var lastReceivedIdentityKey: Data {
        return lastReceivedIdentityKeyIfDifferent ?? identityKey
    }

    public init(
        uniqueId: String,
        identityKey: Data,
        isFirstKnownKey: Bool,
        createdAt: Date,
        verificationState: OWSVerificationState,
        lastReceivedIdentityKey: Data? = nil,
    ) {
        self.id = nil
        self.uniqueId = uniqueId
        self.identityKey = identityKey
        self.isFirstKnownKey = isFirstKnownKey
        self.createdAt = createdAt
        self.verificationState = verificationState
        self.lastReceivedIdentityKeyIfDifferent = lastReceivedIdentityKey == identityKey ? nil : lastReceivedIdentityKey
    }

    public enum CodingKeys: String, CodingKey, ColumnExpression {
        case id
        case recordType
        case uniqueId
        case accountId
        case identityKey
        case createdAt
        case isFirstKnownKey
        case verificationState
        case lastReceivedIdentityKeyIfDifferent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(RowId.self, forKey: .id)
        self.uniqueId = try container.decode(String.self, forKey: .uniqueId)
        self.identityKey = try container.decode(Data.self, forKey: .identityKey)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.isFirstKnownKey = try container.decode(Bool.self, forKey: .isFirstKnownKey)
        self.verificationState = OWSVerificationState(rawValue: UInt64(bitPattern: try container.decode(Int64.self, forKey: .verificationState))) ?? .noLongerVerified
        self.lastReceivedIdentityKeyIfDifferent = try container.decodeIfPresent(Data.self, forKey: .lastReceivedIdentityKeyIfDifferent)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(self.id, forKey: .id)
        try container.encode(0, forKey: .recordType)
        try container.encode(self.uniqueId, forKey: .uniqueId)
        try container.encode(self.uniqueId, forKey: .accountId)
        try container.encode(self.identityKey, forKey: .identityKey)
        try container.encode(self.createdAt, forKey: .createdAt)
        try container.encode(self.isFirstKnownKey, forKey: .isFirstKnownKey)
        try container.encode(Int64(bitPattern: self.verificationState.rawValue), forKey: .verificationState)
        try container.encodeIfPresent(self.lastReceivedIdentityKeyIfDifferent, forKey: .lastReceivedIdentityKeyIfDifferent)
    }

    public var wasIdentityVerified: Bool {
        switch self.verificationState {
        case .verified, .noLongerVerified:
            return true
        case .default, .defaultAcknowledged:
            return false
        }
    }

    public var identityKeyObject: IdentityKey {
        get throws {
            try IdentityKey(publicKey: PublicKey(keyData: identityKey))
        }
    }

    public static func groupContainsUnverifiedMember(
        _ threadUniqueId: String,
        transaction: DBReadTransaction,
    ) -> Bool {
        let identityKeys = groupMemberIdentityKeys(
            in: threadUniqueId,
            matching: .verified,
            negated: true,
            limit: 1,
            tx: transaction,
        )
        return !identityKeys.isEmpty
    }

    public static func noLongerVerifiedIdentityKeys(
        in threadUniqueId: String,
        tx: DBReadTransaction,
    ) -> [SignalServiceAddress: Data] {
        return groupMemberIdentityKeys(in: threadUniqueId, matching: .noLongerVerified, negated: false, tx: tx)
    }

    private static func sqlQueryToFetchIdentityKeys(
        matching verificationState: OWSVerificationState,
        negated: Bool,
        limit: Int,
    ) -> String {
        let limitClause: String
        if limit < Int.max {
            limitClause = "LIMIT \(limit)"
        } else {
            limitClause = ""
        }

        let comparisonOperator = negated ? "!=" : "="
        let recipientIdentity_verificationState = "\(OWSRecipientIdentity.databaseTableName).\(OWSRecipientIdentity.CodingKeys.verificationState.rawValue)"
        let stateClause = "\(recipientIdentity_verificationState) \(comparisonOperator) \(verificationState.rawValue)"

        let groupMember_phoneNumber = "\(TSGroupMember.databaseTableName).\(TSGroupMember.CodingKeys.phoneNumber.rawValue)"
        let groupMember_groupThreadID = "\(TSGroupMember.databaseTableName).\(TSGroupMember.CodingKeys.threadUniqueId.rawValue)"
        let groupMember_serviceIdString = "\(TSGroupMember.databaseTableName).\(TSGroupMember.CodingKeys.serviceId.rawValue)"

        let recipient_id = "\(signalRecipientColumnFullyQualified: .id)"
        let recipient_phoneNumber = "\(signalRecipientColumnFullyQualified: .phoneNumber)"
        let recipient_aciString = "\(signalRecipientColumnFullyQualified: .aciString)"
        let recipient_pniString = "\(signalRecipientColumnFullyQualified: .pni)"
        let recipient_uniqueID = "\(signalRecipientColumnFullyQualified: .uniqueId)"

        let recipientIdentity_uniqueID = "\(OWSRecipientIdentity.databaseTableName).\(OWSRecipientIdentity.CodingKeys.uniqueId.rawValue)"
        let recipientIdentity_identityKey = "\(OWSRecipientIdentity.databaseTableName).\(OWSRecipientIdentity.CodingKeys.identityKey.rawValue)"
        let exceptClause = "\(recipient_aciString) != ?"
        let sql =
            """
                SELECT \(recipient_aciString), \(recipient_phoneNumber), \(recipient_pniString), \(recipientIdentity_identityKey)
                FROM
                    \(SignalRecipient.databaseTableName),
                    \(OWSRecipientIdentity.databaseTableName),
                    \(TSGroupMember.databaseTableName)
                WHERE
                    \(recipient_uniqueID) = \(recipientIdentity_uniqueID)
                    AND \(groupMember_groupThreadID) = ?
                    AND (
                        \(groupMember_serviceIdString) = \(recipient_aciString)
                        OR \(groupMember_serviceIdString) = \(recipient_pniString)
                        OR \(groupMember_phoneNumber) = \(recipient_phoneNumber)
                    )
                    AND \(exceptClause)
                    AND \(stateClause)
                ORDER BY \(recipient_id)
                \(limitClause)
            """
        return sql
    }

    private static func groupMemberIdentityKeys(
        in threadUniqueId: String,
        matching verificationState: OWSVerificationState,
        negated: Bool,
        limit: Int = Int.max,
        tx: DBReadTransaction,
    ) -> [SignalServiceAddress: Data] {
        // There should always be a recipient UUID, but just in case there isn't provide a fake value that won't
        // affect the results of the query.
        let localRecipientAci = DependenciesBridge.shared.tsAccountManager.localIdentifiers(tx: tx)?.aci
        let sql = sqlQueryToFetchIdentityKeys(matching: verificationState, negated: negated, limit: limit)
        return failIfThrows {
            let args = [threadUniqueId, localRecipientAci?.serviceIdUppercaseString ?? "fake"]
            let cursor = try Row.fetchCursor(tx.database, sql: sql, arguments: StatementArguments(args))
            var result = [SignalServiceAddress: Data]()
            while let row = try cursor.next() {
                let normalizedAddress = NormalizedDatabaseRecordAddress(
                    aci: (row[0] as String?).flatMap { try? Aci.parseFrom(serviceIdString: $0) },
                    phoneNumber: row[1],
                    pni: (row[2] as String?).flatMap { try? Pni.parseFrom(serviceIdString: $0) },
                )
                let address = SignalServiceAddress(
                    serviceId: normalizedAddress?.serviceId,
                    phoneNumber: normalizedAddress?.phoneNumber,
                )
                result[address] = row[3]
            }
            return result
        }
    }

    static func buildVerifiedProto(
        destinationAci: Aci,
        identityKey: Data,
        verificationState: OWSVerificationState,
        paddingBytesLength: UInt,
    ) -> SSKProtoVerified {
        owsAssertDebug(identityKey.count == OWSIdentityManagerImpl.Constants.identityKeyLength)
        // We only sync users marking as verified. Never sync the conflicted state;
        // the sibling device will figure that out on its own.
        owsAssertDebug(verificationState != .noLongerVerified)

        let verifiedBuilder = SSKProtoVerified.builder()
        verifiedBuilder.setDestinationAciBinary(destinationAci.serviceIdBinary)
        verifiedBuilder.setIdentityKey(identityKey)
        verifiedBuilder.setState(verificationState.protoState)
        if paddingBytesLength > 0 {
            // We add the same amount of padding in the VerificationStateSync message
            // and its corresponding NullMessage so that the sync message is
            // indistinguishable from an outgoing Sent transcript corresponding to the
            // NullMessage. We pad the NullMessage so as to obscure its content. The
            // sync message (like all sync messages) will be *additionally* padded by
            // the superclass while being sent. The end result is we send a NullMessage
            // of a non-distinct size, and a verification sync which is ~1-512 bytes
            // larger than that.
            verifiedBuilder.setNullMessage(Randomness.generateRandomBytes(paddingBytesLength))
        }
        return verifiedBuilder.buildInfallibly()
    }

    // MARK: - Fetching

    static func fetch(
        recipientUniqueId: RecipientUniqueId,
        tx: DBReadTransaction,
    ) -> OWSRecipientIdentity? {
        return failIfThrows {
            try OWSRecipientIdentity
                .filter(CodingKeys.uniqueId == recipientUniqueId)
                .fetchOne(tx.database)
        }
    }

    // MARK: - Writes

    mutating func insert(tx: DBWriteTransaction) {
        failIfThrows { try self.insert(tx.database) }
    }

    func delete(tx: DBWriteTransaction) {
        failIfThrows { _ = try self.delete(tx.database) }
    }

    mutating func updateWith(
        verificationState: OWSVerificationState,
        tx: DBWriteTransaction,
    ) {
        self.verificationState = verificationState
        updateColumns(
            [
                CodingKeys.verificationState
                    .set(to: Int64(bitPattern: verificationState.rawValue)),
            ],
            tx: tx,
        )
    }

    /// Replaces the identity key, and resets the fields derived from it.
    mutating func updateWith(
        identityKey: Data,
        isFirstKnownKey: Bool,
        createdAt: Date,
        verificationState: OWSVerificationState,
        tx: DBWriteTransaction,
    ) {
        self.identityKey = identityKey
        self.isFirstKnownKey = isFirstKnownKey
        self.createdAt = createdAt
        self.verificationState = verificationState
        self.lastReceivedIdentityKeyIfDifferent = nil
        updateColumns(
            [
                CodingKeys.identityKey.set(to: identityKey),
                CodingKeys.isFirstKnownKey.set(to: isFirstKnownKey),
                CodingKeys.createdAt.set(to: createdAt.timeIntervalSince1970),
                CodingKeys.verificationState
                    .set(to: Int64(bitPattern: verificationState.rawValue)),
                CodingKeys.lastReceivedIdentityKeyIfDifferent.set(to: nil),
            ],
            tx: tx,
        )
    }

    mutating func updateWith(
        lastReceivedIdentityKey: Data,
        tx: DBWriteTransaction,
    ) {
        let lastReceivedIdentityKeyIfDifferent = lastReceivedIdentityKey == identityKey ? nil : lastReceivedIdentityKey
        self.lastReceivedIdentityKeyIfDifferent = lastReceivedIdentityKeyIfDifferent
        updateColumns(
            [
                CodingKeys.lastReceivedIdentityKeyIfDifferent.set(to: lastReceivedIdentityKeyIfDifferent),
            ],
            tx: tx,
        )
    }

    /// Updates only the given columns, on the row matching this identity's
    /// `uniqueId`.
    private func updateColumns(
        _ assignments: [ColumnAssignment],
        tx: DBWriteTransaction,
    ) {
        failIfThrows {
            _ = try OWSRecipientIdentity
                .filter(CodingKeys.uniqueId == uniqueId)
                .updateAll(tx.database, assignments)
        }
    }

    // MARK: - MutablePersistableRecord

    public mutating func didInsert(with rowID: Int64, for column: String?) {
        id = RowId(rawValue: rowID)
    }
}
