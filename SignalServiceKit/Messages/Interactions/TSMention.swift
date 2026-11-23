//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import GRDB
public import LibSignalClient

public struct TSMention: Codable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "model_TSMention"
    public static let databaseDateEncodingStrategy: DatabaseDateEncodingStrategy = .timeIntervalSince1970
    public static let databaseDateDecodingStrategy: DatabaseDateDecodingStrategy = .timeIntervalSince1970

    public typealias RowId = RowIdType<TSMention>

    public enum CodingKeys: String, CodingKey, ColumnExpression {
        case id
        case recordType
        case uniqueId
        case uniqueMessageId
        case uniqueThreadId
        case aciString = "uuidString"
        case creationTimestamp
    }

    public private(set) var id: RowId?

    public let uniqueId: String
    public let uniqueMessageId: String

    public let uniqueThreadId: String
    public let aciString: String
    public let creationDate: Date

    public init(uniqueMessageId: String, uniqueThreadId: String, aci: Aci) {
        self.uniqueId = UUID().uuidString
        self.uniqueMessageId = uniqueMessageId
        self.uniqueThreadId = uniqueThreadId
        self.aciString = aci.serviceIdUppercaseString
        self.creationDate = Date()
    }

    // MARK: - Codable

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decodeIfPresent(RowId.self, forKey: .id)
        uniqueId = try container.decode(String.self, forKey: .uniqueId)

        uniqueMessageId = try container.decode(String.self, forKey: .uniqueMessageId)
        uniqueThreadId = try container.decode(String.self, forKey: .uniqueThreadId)
        aciString = try container.decode(String.self, forKey: .aciString)
        creationDate = try container.decode(Date.self, forKey: .creationTimestamp)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try id.map { try container.encode($0, forKey: .id) }
        try container.encode(0, forKey: .recordType)
        try container.encode(uniqueId, forKey: .uniqueId)

        try container.encode(uniqueMessageId, forKey: .uniqueMessageId)
        try container.encode(uniqueThreadId, forKey: .uniqueThreadId)
        try container.encode(aciString, forKey: .aciString)
        try container.encode(creationDate, forKey: .creationTimestamp)
    }

    public mutating func didInsert(with rowID: Int64, for column: String?) {
        id = RowId(rawValue: rowID)
    }

    // MARK: -

    public static func fetchCursor(tx: DBReadTransaction) -> FailIfThrowsRecordCursor<TSMention> {
        return FailIfThrowsRecordCursor {
            return try TSMention.fetchCursor(tx.database)
        }
    }

    mutating func insert(tx: DBWriteTransaction) {
        failIfThrows { try self.insert(tx.database) }
    }

    func delete(tx: DBWriteTransaction) {
        failIfThrows { try self.delete(tx.database) }
    }
}
