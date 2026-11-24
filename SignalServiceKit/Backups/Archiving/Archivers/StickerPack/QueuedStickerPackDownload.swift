//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB

/// Queue table used to track pending sticker pack downloads. Used in backup restore and storage service.
struct QueuedStickerPackDownload: Codable, FetchableRecord, MutablePersistableRecord {

    typealias RowId = RowIdType<QueuedStickerPackDownload>

    /// Sqlite row id
    private(set) var id: RowId?

    let packId: Data
    let packKey: Data
    let sortOrder: Int64?
    let wasLocallyInitiated: Bool

    // MARK: FetchableRecord

    static var databaseTableName: String { "BackupStickerPackDownloadQueue" }

    // MARK: MutablePersistableRecord

    mutating func didInsert(with rowID: Int64, for column: String?) {
        self.id = RowId(rawValue: rowID)
    }

    enum CodingKeys: CodingKey {
        case id
        case packId
        case packKey
        case sortOrder
        case wasLocallyInitiated
    }
}
