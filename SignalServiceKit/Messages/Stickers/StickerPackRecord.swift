//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import GRDB

/// Uniquely identifies a sticker pack, independent of its pack key.
/// Used when constructing records for StorageService.
public struct StickerPackId: Hashable, Codable {
    public let packId: Data

    public init(packId: Data) {
        self.packId = packId

    }
}

public struct StickerPackRecord: Codable, FetchableRecord, MutablePersistableRecord, Equatable {
    public static let databaseTableName: String = "model_StickerPack"

    public typealias RowId = RowIdType<StickerPackRecord>

    public internal(set) var id: RowId?
    public let uniqueId: String
    public let info: StickerPackInfo
    public let title: String?
    public let author: String?
    public let cover: StickerPackItem
    public let items: [StickerPackItem]
    public let dateCreated: Date
    public private(set) var isInstalled: Bool
    public private(set) var sortOrder: Int64
    public private(set) var uninstalledAt: Int64
    public private(set) var isHidden: Bool
    public private(set) var unhiddenAt: Int64

    public enum CodingKeys: String, CodingKey, ColumnExpression {
        case id
        case recordType
        case uniqueId
        case author
        case cover
        case dateCreated
        case info
        case isInstalled
        case items
        case title
        case sortOrder
        case uninstalledAt
        case isHidden
        case unhiddenAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(RowId.self, forKey: .id)
        self.uniqueId = try container.decode(String.self, forKey: .uniqueId)
        let infoData = try container.decode(Data.self, forKey: .info)
        guard let info = try NSKeyedUnarchiver.unarchivedObject(ofClass: StickerPackInfo.self, from: infoData) else {
            throw DecodingError.dataCorruptedError(
                forKey: .info,
                in: container,
                debugDescription: "Missing StickerPackInfo!",
            )
        }
        self.info = info
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.author = try container.decodeIfPresent(String.self, forKey: .author)
        let coverData = try container.decode(Data.self, forKey: .cover)
        guard let cover = try NSKeyedUnarchiver.unarchivedObject(ofClass: StickerPackItem.self, from: coverData) else {
            throw DecodingError.dataCorruptedError(
                forKey: .cover,
                in: container,
                debugDescription: "Missing cover StickerPackItem!",
            )
        }
        self.cover = cover
        let itemsData = try container.decode(Data.self, forKey: .items)
        guard let items = try NSKeyedUnarchiver.unarchivedArrayOfObjects(ofClass: StickerPackItem.self, from: itemsData) else {
            throw DecodingError.dataCorruptedError(
                forKey: .items,
                in: container,
                debugDescription: "Missing StickerPackItems!",
            )
        }
        self.items = items
        self.dateCreated = Date(timeIntervalSince1970: try container.decode(TimeInterval.self, forKey: .dateCreated))
        self.isInstalled = try container.decode(Bool.self, forKey: .isInstalled)
        self.sortOrder = try container.decode(Int64.self, forKey: .sortOrder)
        self.uninstalledAt = try container.decode(Int64.self, forKey: .uninstalledAt)
        self.isHidden = try container.decode(Bool.self, forKey: .isHidden)
        self.unhiddenAt = try container.decode(Int64.self, forKey: .unhiddenAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(self.id, forKey: .id)
        try container.encode(self.uniqueId, forKey: .uniqueId)
        try container.encode(0, forKey: .recordType)
        try container.encode(
            try NSKeyedArchiver.archivedData(withRootObject: self.info, requiringSecureCoding: true),
            forKey: .info,
        )
        try container.encodeIfPresent(self.title, forKey: .title)
        try container.encodeIfPresent(self.author, forKey: .author)
        try container.encode(
            try NSKeyedArchiver.archivedData(withRootObject: self.cover, requiringSecureCoding: true),
            forKey: .cover,
        )
        try container.encode(
            try NSKeyedArchiver.archivedData(withRootObject: self.items as NSArray, requiringSecureCoding: true),
            forKey: .items,
        )
        try container.encode(self.dateCreated.timeIntervalSince1970, forKey: .dateCreated)
        try container.encode(self.isInstalled, forKey: .isInstalled)
        try container.encode(self.sortOrder, forKey: .sortOrder)
        try container.encode(self.uninstalledAt, forKey: .uninstalledAt)
        try container.encode(self.isHidden, forKey: .isHidden)
        try container.encode(self.unhiddenAt, forKey: .unhiddenAt)
    }

    public static func ==(lhs: StickerPackRecord, rhs: StickerPackRecord) -> Bool {
        guard lhs.author == rhs.author else { return false }
        guard lhs.cover == rhs.cover else { return false }
        guard lhs.dateCreated == rhs.dateCreated else { return false }
        guard lhs.info == rhs.info else { return false }
        guard lhs.isInstalled == rhs.isInstalled else { return false }
        guard lhs.items == rhs.items else { return false }
        guard lhs.title == rhs.title else { return false }
        guard lhs.sortOrder == rhs.sortOrder else { return false }
        guard lhs.uninstalledAt == rhs.uninstalledAt else { return false }
        guard lhs.isHidden == rhs.isHidden else { return false }
        guard lhs.unhiddenAt == rhs.unhiddenAt else { return false }
        return true
    }

    init(
        info: StickerPackInfo,
        title: String?,
        author: String?,
        cover: StickerPackItem,
        items: [StickerPackItem],
    ) {
        owsAssertDebug(!info.packId.isEmpty)
        owsAssertDebug(!info.packKey.isEmpty)
        owsAssertDebug(!items.isEmpty)
        self.init(
            id: nil,
            uniqueId: Self.uniqueId(forStickerPackInfo: info),
            info: info,
            title: title,
            author: author,
            cover: cover,
            items: items,
            dateCreated: Date(),
            isInstalled: false,
            sortOrder: 0,
            uninstalledAt: 0,
            isHidden: false,
            unhiddenAt: 0,
        )
    }

    // Stub record to represent a hidden pack. Only has sticker pack info and uninstalled time (for storage service)
    static func hiddenStub(info: StickerPackInfo, uninstalledAt: Int64 = 0) -> StickerPackRecord {
        return StickerPackRecord(
            id: nil,
            uniqueId: Self.uniqueId(forStickerPackInfo: info),
            info: info,
            title: nil,
            author: nil,
            cover: StickerPackItem(stickerId: 0, emojiString: "", contentType: nil),
            items: [],
            dateCreated: Date(),
            isInstalled: false,
            sortOrder: 0,
            uninstalledAt: uninstalledAt,
            isHidden: true,
            unhiddenAt: 0,
        )
    }

    // Record that represents a pack that was remotely deleted or remotely unhidden from storage service (missing a packKey).
    static func tombstone(packId: Data, uninstalledAt: Int64, unhiddenAt: Int64 = 0) -> StickerPackRecord {
        let info = StickerPackInfo(tombstonePackId: packId)
        return StickerPackRecord(
            id: nil,
            uniqueId: Self.uniqueId(forStickerPackInfo: info),
            info: info,
            title: nil,
            author: nil,
            cover: StickerPackItem(stickerId: 0, emojiString: "", contentType: nil),
            items: [],
            dateCreated: Date(),
            isInstalled: false,
            sortOrder: 0,
            uninstalledAt: uninstalledAt,
            isHidden: false,
            unhiddenAt: unhiddenAt,
        )
    }

    public var isTombstone: Bool {
        return packKey.isEmpty
    }

    /// Represents rows that have incomplete data.
    public var isStub: Bool {
        return isTombstone || isHidden
    }

    private init(
        id: RowId?,
        uniqueId: String,
        info: StickerPackInfo,
        title: String?,
        author: String?,
        cover: StickerPackItem,
        items: [StickerPackItem],
        dateCreated: Date,
        isInstalled: Bool,
        sortOrder: Int64,
        uninstalledAt: Int64,
        isHidden: Bool,
        unhiddenAt: Int64,
    ) {
        self.id = id
        self.uniqueId = uniqueId
        self.info = info
        self.title = title
        self.author = author
        self.cover = cover
        self.items = items
        self.dateCreated = dateCreated
        self.isInstalled = isInstalled
        self.sortOrder = sortOrder
        self.uninstalledAt = uninstalledAt
        self.isHidden = isHidden
        self.unhiddenAt = unhiddenAt
    }

    public var packId: Data {
        // This was the effective behavior in Swift via Obj-C.
        return self.info.packId ?? Data()
    }

    public var packKey: Data {
        // This was the effective behavior in Swift via Obj-C.
        return self.info.packKey ?? Data()
    }

    public var coverInfo: StickerInfo {
        let packId = self.info.packId
        let packKey = self.info.packKey
        return StickerInfo(packId: packId ?? Data(), packKey: packKey ?? Data(), stickerId: self.cover.stickerId)
    }

    public func stickerInfos() -> [StickerInfo] {
        return self.items.map({ $0.stickerInfoWith(stickerPack: self) })
    }

    static func uniqueId(forStickerPackInfo stickerPackInfo: StickerPackInfo) -> String {
        return stickerPackInfo.asKey
    }

    mutating func updateWith(isInstalled: Bool, tx: DBWriteTransaction) {
        self.isInstalled = isInstalled
        updateColumns([CodingKeys.isInstalled.set(to: isInstalled)], tx: tx)
    }

    mutating func updateWith(sortOrder: Int64, tx: DBWriteTransaction) {
        self.sortOrder = sortOrder
        updateColumns([CodingKeys.sortOrder.set(to: sortOrder)], tx: tx)
    }

    mutating func updateWith(isInstalled: Bool, sortOrder: Int64, tx: DBWriteTransaction) {
        self.isInstalled = isInstalled
        self.sortOrder = sortOrder
        var assignments = [
            CodingKeys.isInstalled.set(to: isInstalled),
            CodingKeys.sortOrder.set(to: sortOrder),
        ]
        if isInstalled {
            self.uninstalledAt = 0
            self.isHidden = false
            assignments.append(CodingKeys.uninstalledAt.set(to: 0))
            assignments.append(CodingKeys.isHidden.set(to: false))
        }
        updateColumns(assignments, tx: tx)
    }

    mutating func updateWith(uninstalledAt: UInt64, tx: DBWriteTransaction) {
        self.isInstalled = false
        self.uninstalledAt = Int64(clamping: uninstalledAt)
        updateColumns(
            [
                CodingKeys.isInstalled.set(to: false),
                CodingKeys.uninstalledAt.set(to: self.uninstalledAt),
            ],
            tx: tx,
        )
    }

    mutating func updateWith(unhiddenAt: UInt64, tx: DBWriteTransaction) {
        self.isHidden = false
        self.unhiddenAt = Int64(clamping: unhiddenAt)
        updateColumns(
            [
                CodingKeys.isHidden.set(to: false),
                CodingKeys.unhiddenAt.set(to: self.unhiddenAt),
            ],
            tx: tx,
        )
    }

    /// Updates only the given columns, on the row matching this pack's
    /// `uniqueId`. A no-op if no such row exists.
    private func updateColumns(_ assignments: [ColumnAssignment], tx: DBWriteTransaction) {
        failIfThrows {
            _ = try StickerPackRecord
                .filter(CodingKeys.uniqueId == uniqueId)
                .updateAll(tx.database, assignments)
        }
    }

    func item(forStickerId stickerId: UInt32) -> StickerPackItem? {
        if cover.stickerId == stickerId { return cover }
        return items.first { $0.stickerId == stickerId }
    }

    // Whether a pack should be visible in the sticker pack management. Useful when fetching packs but you want to filter out any stub packs (tombstoned or hidden)
    func isVisible() -> Bool {
        return !isStub && (isInstalled || StickerManager.isDefaultStickerPack(packId: packId))
    }

    static func allHiddenStickerPacks(tx: DBReadTransaction) -> [StickerPackRecord] {
        return failIfThrows {
            try StickerPackRecord
                .filter(Column(CodingKeys.isHidden) == true)
                .fetchAll(tx.database)
        }
    }

    static func maxInstalledSortOrder(tx: DBReadTransaction) -> Int64? {
        return failIfThrows {
            try StickerPackRecord
                .filter(Column(CodingKeys.isInstalled) == true)
                .select(max(Column(CodingKeys.sortOrder)), as: Int64.self)
                .fetchOne(tx.database)
        }
    }

    // MARK: -

    public mutating func didInsert(with rowID: Int64, for column: String?) {
        id = RowId(rawValue: rowID)
    }

    static func fetch(uniqueId: String, tx: DBReadTransaction) -> StickerPackRecord? {
        return failIfThrows {
            return try StickerPackRecord
                .filter(CodingKeys.uniqueId == uniqueId)
                .fetchOne(tx.database)
        }
    }

    static func fetchAll(tx: DBReadTransaction) -> [StickerPackRecord] {
        return failIfThrows {
            return try StickerPackRecord.fetchAll(tx.database)
        }
    }

    mutating func insert(tx: DBWriteTransaction) {
        failIfThrows { try self.insert(tx.database) }
    }

    func delete(tx: DBWriteTransaction) {
        failIfThrows { try self.delete(tx.database) }
    }
}
