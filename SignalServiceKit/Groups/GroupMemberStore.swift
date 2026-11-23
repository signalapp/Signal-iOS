//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB
import LibSignalClient

struct GroupMemberStore {

    // MARK: - Writes

    func insert(fullGroupMember groupMember: inout TSGroupMember, tx: DBWriteTransaction) {
        failIfThrows { try groupMember.insert(tx.database) }
    }

    func update(
        fullGroupMember groupMember: inout TSGroupMember,
        lastInteractionTimestamp: UInt64,
        tx: DBWriteTransaction,
    ) {
        groupMember.lastInteractionTimestamp = lastInteractionTimestamp
        failIfThrows {
            _ = try TSGroupMember
                .filter(TSGroupMember.CodingKeys.uniqueId == groupMember.uniqueId)
                .updateAll(
                    tx.database,
                    TSGroupMember.CodingKeys.lastInteractionTimestamp
                        .set(to: lastInteractionTimestamp),
                )
        }
    }

    func remove(fullGroupMember groupMember: TSGroupMember, tx: DBWriteTransaction) {
        failIfThrows { _ = try groupMember.delete(tx.database) }
    }

    // MARK: - Reads

    func fetchFullGroupMember(
        address: SignalServiceAddress,
        groupThreadId: String,
        tx: DBReadTransaction,
    ) -> TSGroupMember? {
        let sql = """
            SELECT * FROM \(TSGroupMember.databaseTableName)
            WHERE (\(TSGroupMember.CodingKeys.serviceId.rawValue) = ? OR \(TSGroupMember.CodingKeys.serviceId.rawValue) IS NULL)
            AND (\(TSGroupMember.CodingKeys.phoneNumber.rawValue) = ? OR \(TSGroupMember.CodingKeys.phoneNumber.rawValue) IS NULL)
            AND NOT (\(TSGroupMember.CodingKeys.serviceId.rawValue) IS NULL AND \(TSGroupMember.CodingKeys.phoneNumber.rawValue) IS NULL)
            AND \(TSGroupMember.CodingKeys.threadUniqueId.rawValue) = ?
            LIMIT 1
        """
        return failIfThrows {
            try TSGroupMember.fetchOne(
                tx.database,
                sql: sql,
                arguments: [address.serviceIdUppercaseString, address.phoneNumber, groupThreadId],
            )
        }
    }

    func fetchFullGroupMember(
        aci: Aci,
        groupThreadId: String,
        tx: DBReadTransaction,
    ) -> TSGroupMember? {
        return failIfThrows {
            try TSGroupMember
                .filter(TSGroupMember.CodingKeys.serviceId == aci.serviceIdUppercaseString)
                .filter(TSGroupMember.CodingKeys.threadUniqueId == groupThreadId)
                .fetchOne(tx.database)
        }
    }

    /// Sorted by most recent interaction first.
    func sortedGroupThreadUniqueIds(
        withFullMember address: SignalServiceAddress,
        tx: DBReadTransaction,
    ) -> [String] {
        let sql = """
            SELECT \(TSGroupMember.CodingKeys.threadUniqueId.rawValue)
            FROM \(TSGroupMember.databaseTableName)
            WHERE (\(TSGroupMember.CodingKeys.serviceId.rawValue) = ? OR \(TSGroupMember.CodingKeys.serviceId.rawValue) IS NULL)
            AND (\(TSGroupMember.CodingKeys.phoneNumber.rawValue) = ? OR \(TSGroupMember.CodingKeys.phoneNumber.rawValue) IS NULL)
            AND NOT (\(TSGroupMember.CodingKeys.serviceId.rawValue) IS NULL AND \(TSGroupMember.CodingKeys.phoneNumber.rawValue) IS NULL)
            ORDER BY \(TSGroupMember.CodingKeys.lastInteractionTimestamp.rawValue) DESC
        """
        return failIfThrows {
            try String.fetchAll(
                tx.database,
                sql: sql,
                arguments: [address.serviceIdUppercaseString, address.phoneNumber],
            )
        }
    }

    func groupThreadUniqueIds(withFullMember serviceId: ServiceId, tx: DBReadTransaction) -> [String] {
        let sql = """
            SELECT \(TSGroupMember.CodingKeys.threadUniqueId.rawValue)
            FROM \(TSGroupMember.databaseTableName)
            WHERE \(TSGroupMember.CodingKeys.serviceId.rawValue) = ?
        """
        return failIfThrows {
            try String.fetchAll(
                tx.database,
                sql: sql,
                arguments: [serviceId.serviceIdUppercaseString],
            )
        }
    }

    func groupThreadUniqueIds(withFullMember phoneNumber: E164, tx: DBReadTransaction) -> [String] {
        let sql = """
            SELECT \(TSGroupMember.CodingKeys.threadUniqueId.rawValue)
            FROM \(TSGroupMember.databaseTableName)
            WHERE \(TSGroupMember.CodingKeys.phoneNumber.rawValue) = ?
        """
        return failIfThrows {
            return try String.fetchAll(
                tx.database,
                sql: sql,
                arguments: [phoneNumber.stringValue],
            )
        }
    }

    func sortedFullGroupMembers(in groupThreadId: String, tx: DBReadTransaction) -> [TSGroupMember] {
        let sql = """
            SELECT * FROM \(TSGroupMember.databaseTableName)
            WHERE \(TSGroupMember.CodingKeys.threadUniqueId.rawValue) = ?
            ORDER BY \(TSGroupMember.CodingKeys.lastInteractionTimestamp.rawValue) DESC
        """
        return failIfThrows {
            try TSGroupMember.fetchAll(
                tx.database,
                sql: sql,
                arguments: [groupThreadId],
            )
        }
    }
}
