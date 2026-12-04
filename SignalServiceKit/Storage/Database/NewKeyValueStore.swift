//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import GRDB

/// An efficient-on-disk Key-Value Store.
///
/// This type is capable of storing boolean, integer, double, string, and
/// data values. They are stored in SQLite-native representations. It is not
/// natively capable of storing "complex" objects encoded via JSONEncoder or
/// NSKeyedArchiver; callers should convert these to Data themselves.
///
/// This type is not backwards compatible with `KeyValueStore` (except for
/// `Data` values), though `KeyValueStoreMigrator` can migrate values to the
/// new representation.
public struct NewKeyValueStore {
    enum TableMetadata {
        enum Columns {
            static let collection = "collection"
            static let key = "key"
            static let value = "value"
        }

        static let tableName = "keyvalue"
    }

    static var tableName: String { TableMetadata.tableName }
    static var collectionColumnName: String { TableMetadata.Columns.collection }

    private let collection: String

    public init(collection: String) {
        self.collection = collection
    }

    /// Remove all values or crash if an error occurs.
    public func removeAll(tx: DBWriteTransaction) {
        failIfThrowsDatabaseError { () throws(GRDB.DatabaseError) in
            try self.removeAllOrThrow(tx: tx)
        }
    }

    /// Remove all values or throw the error that occurs.
    public func removeAllOrThrow(tx: DBWriteTransaction) throws(GRDB.DatabaseError) {
        return try withDatabaseError { try self._removeAllOrThrow(tx: tx) }
    }

    /// Fetch all the keys or crash if an error occurs.
    public func fetchKeys(tx: DBReadTransaction) -> [String] {
        return failIfThrowsDatabaseError { () throws(GRDB.DatabaseError) in
            return try self.fetchKeysOrThrow(tx: tx)
        }
    }

    /// Fetch all the keys or throw the error that occurs.
    public func fetchKeysOrThrow(tx: DBReadTransaction) throws(GRDB.DatabaseError) -> [String] {
        return try withDatabaseError { try self._getKeysOrThrow(tx: tx) }
    }

    /// Fetch a value (or nil if it doesn't exist) or crash if an error occurs.
    public func fetchValue<T: KeyValueStoreValue>(_ type: T.Type, forKey key: String, tx: DBReadTransaction) -> T? {
        return failIfThrowsDatabaseError { () throws(GRDB.DatabaseError) in
            return try fetchValueOrThrow(T.self, forKey: key, tx: tx)
        }
    }

    /// Fetch a value (or nil if it doesn't exist) or throw the error that occurs.
    public func fetchValueOrThrow<T: KeyValueStoreValue>(_ type: T.Type, forKey key: String, tx: DBReadTransaction) throws(GRDB.DatabaseError) -> T? {
        return try withDatabaseError {
            return try self._getValueOrThrow(T.DatabaseType.self, key: key, tx: tx).map(T.init(keyValueStoreValue:))
        }
    }

    /// Fetch and decode a value (or return nil if it doesn't exist).
    ///
    /// - Throws: Errors encountered while decoding. Errors encountered while
    /// fetching result in crashes.
    public func fetchJSONAsValue<T: Decodable>(_ type: T.Type, forKey key: String, tx: DBReadTransaction) throws -> T? {
        let encodedValue = fetchValue(Data.self, forKey: key, tx: tx)
        return try encodedValue.map { try JSONDecoder().decode(T.self, from: $0) }
    }

    /// Write/clear a value or crash if an error occurs.
    public func writeValue<T: KeyValueStoreValue>(_ value: T?, forKey key: String, tx: DBWriteTransaction) {
        failIfThrowsDatabaseError { () throws(GRDB.DatabaseError) in
            try writeValueOrThrow(value, forKey: key, tx: tx)
        }
    }

    /// Write/clear a value or throw the error that occurs.
    public func writeValueOrThrow<T: KeyValueStoreValue>(_ value: T?, forKey key: String, tx: DBWriteTransaction) throws(GRDB.DatabaseError) {
        try withDatabaseError { try self._setValueOrThrow(value?.keyValueStoreValue, key: key, tx: tx) }
    }

    /// Write/clear a value or crash if an error occurs.
    ///
    /// Unlike `fetchJSONAsValue`, this method assumes all in-memory values are
    /// well-formed and can be serialized to JSON.
    public func writeValueAsJSON<T: Encodable>(_ encodableValue: T?, forKey key: String, tx: DBWriteTransaction) {
        let encodedValue = failIfThrows { try encodableValue.map { try JSONEncoder().encode($0) } }
        writeValue(encodedValue, forKey: key, tx: tx)
    }

    /// Clear a value or crash if an error occurs.
    public func removeValue(forKey key: String, tx: DBWriteTransaction) {
        failIfThrowsDatabaseError { () throws(GRDB.DatabaseError) in
            try self.removeValueOrThrow(forKey: key, tx: tx)
        }
    }

    /// Clear a value or throw the error that occurs.
    public func removeValueOrThrow(forKey key: String, tx: DBWriteTransaction) throws(GRDB.DatabaseError) {
        try self.writeValueOrThrow(nil as Data?, forKey: key, tx: tx)
    }

    private func withDatabaseError<T>(_ block: () throws -> T) throws(GRDB.DatabaseError) -> T {
        do {
            return try block()
        } catch {
            throw error.forceCastToDatabaseError()
        }
    }

    public static func logCollectionStatistics(tx: DBReadTransaction) {
        Logger.info("KeyValueStore statistics:")
        do {
            let sql = """
            SELECT \(TableMetadata.Columns.collection), COUNT(*)
            FROM \(TableMetadata.tableName)
            GROUP BY \(TableMetadata.Columns.collection)
            ORDER BY COUNT(*) DESC
            LIMIT 10
            """
            let cursor = try Row.fetchCursor(tx.database, sql: sql)
            while let row = try cursor.next() {
                let collection: String = row[0]
                let count: Int64 = row[1]
                Logger.info("- \(collection): \(count) items")
            }
        } catch {
            Logger.warn("\(error.grdbErrorForLogging)")
        }
    }

    // MARK: - CRUD Methods

    private func _getValueOrThrow<T: DatabaseValueConvertible>(_ type: T.Type, key: String, tx: DBReadTransaction) throws -> T? {
        return try T.fetchOne(
            tx.database,
            sql: """
            SELECT \(TableMetadata.Columns.value)
            FROM \(TableMetadata.tableName)
            WHERE
                \(TableMetadata.Columns.key) = ?
                AND \(TableMetadata.Columns.collection) == ?
            """,
            arguments: [key, collection],
        )
    }

    private func _getKeysOrThrow(tx: DBReadTransaction) throws -> [String] {
        return try String.fetchAll(
            tx.database,
            sql: """
            SELECT \(TableMetadata.Columns.key)
            FROM \(TableMetadata.tableName)
            WHERE \(TableMetadata.Columns.collection) == ?
            """,
            arguments: [collection],
        )
    }

    private func _setValueOrThrow<T: DatabaseValueConvertible>(_ value: T?, key: String, tx: DBWriteTransaction) throws {
        let sql: String
        let arguments: StatementArguments
        if let value {
            // See: https://www.sqlite.org/lang_UPSERT.html
            sql = """
            INSERT INTO \(TableMetadata.tableName) (
                \(TableMetadata.Columns.key),
                \(TableMetadata.Columns.collection),
                \(TableMetadata.Columns.value)
            ) VALUES (?, ?, ?)
            ON CONFLICT (
                \(TableMetadata.Columns.key),
                \(TableMetadata.Columns.collection)
            ) DO UPDATE
            SET \(TableMetadata.Columns.value) = ?
            """
            arguments = [key, collection, value, value]
        } else {
            // Setting to nil is a delete.
            sql = """
            DELETE FROM \(TableMetadata.tableName)
            WHERE
                \(TableMetadata.Columns.key) == ?
                AND \(TableMetadata.Columns.collection) == ?
            """
            arguments = [key, collection]
        }

        let statement = try tx.database.cachedStatement(sql: sql)
        try statement.setArguments(arguments)
        try statement.execute()
    }

    private func _removeAllOrThrow(tx: DBWriteTransaction) throws {
        try tx.database.execute(
            sql: """
            DELETE
            FROM \(TableMetadata.tableName)
            WHERE \(TableMetadata.Columns.collection) == ?
            """,
            arguments: [collection],
        )
    }
}

// MARK: -

// These "implement" the on-disk representation for primitives supported by
// NewKeyValueStore. They are typically "put the value directly in SQLite",
// though there are two exceptions for things that (1) can be represented
// in both SQLite & Swift, (2) have a non-failable path between those
// representations, and (3) aren't bridged automatically. (A UInt64 can be
// stored in the database, but we need to pass it to SQLite as an Int64,
// and we need to read it back as an Int64.)

public protocol KeyValueStoreValue<DatabaseType> {
    associatedtype DatabaseType where DatabaseType: DatabaseValueConvertible
    var keyValueStoreValue: DatabaseType { get }
    init(keyValueStoreValue: DatabaseType)
}

extension Data: KeyValueStoreValue {
    public var keyValueStoreValue: Data { self }
    public init(keyValueStoreValue: Data) { self = keyValueStoreValue }
}

extension String: KeyValueStoreValue {
    public var keyValueStoreValue: String { self }
    public init(keyValueStoreValue: String) { self = keyValueStoreValue }
}

extension Bool: KeyValueStoreValue {
    public var keyValueStoreValue: Bool { self }
    public init(keyValueStoreValue: Bool) { self = keyValueStoreValue }
}

extension Double: KeyValueStoreValue {
    public var keyValueStoreValue: Double { self }
    public init(keyValueStoreValue: Double) { self = keyValueStoreValue }
}

extension Int64: KeyValueStoreValue {
    public var keyValueStoreValue: Int64 { self }
    public init(keyValueStoreValue: Int64) { self = keyValueStoreValue }
}

extension UInt64: KeyValueStoreValue {
    public var keyValueStoreValue: Int64 { Int64(bitPattern: self) }
    public init(keyValueStoreValue: Int64) { self.init(bitPattern: keyValueStoreValue) }
}

extension Date: KeyValueStoreValue {
    public var keyValueStoreValue: Double { self.timeIntervalSince1970 }
    public init(keyValueStoreValue: Double) { self.init(timeIntervalSince1970: keyValueStoreValue) }
}

// MARK: -

struct KeyValueStoreMigrator {
    private let collection: String

    init(collection: String) {
        self.collection = collection
    }

    func fetchKeys(tx: DBReadTransaction) throws -> [String] {
        return try String.fetchAll(
            tx.database,
            sql: "SELECT key FROM keyvalue WHERE collection = ?",
            arguments: [collection],
        )
    }

    /// Migrate a single NSKeyedArchiver-encoded value.
    ///
    /// If an error occurs fetching from/writing to the database, that error is rethrown.
    ///
    /// If an error occurs when parsing an NSKeyedArchiver-encoded value, that
    /// error is not thrown, and the value is deleted. This maintains the old
    /// behavior where decoding errors behave as if the value isn't set.
    private func _migrateKey(
        _ key: String,
        tx: DBWriteTransaction,
        migrateValue: (Data) -> (any DatabaseValueConvertible)?,
    ) throws {
        let oldValue = try Data.fetchOne(
            tx.database,
            sql: "SELECT value FROM keyvalue WHERE collection = ? AND key = ?",
            arguments: [collection, key],
        )
        guard let oldValue else {
            // The representation of `nil` doesn't change.
            return
        }
        let newValue = migrateValue(oldValue)
        guard let newValue else {
            Logger.error("Couldn't migrate '\(key)' in '\(collection)' because it was malformed.")
            try tx.database.execute(
                sql: "DELETE FROM keyvalue WHERE collection = ? AND key = ?",
                arguments: [collection, key],
            )
            return
        }
        try tx.database.execute(
            sql: "UPDATE keyvalue SET value = ? WHERE collection = ? AND key = ?",
            arguments: [newValue, collection, key],
        )
    }

    func migrateKey<V1Type: NSObject & NSSecureCoding, V2Type: DatabaseValueConvertible>(
        _ key: String,
        withValueOfType oldType: V1Type.Type,
        toNewValue migrateValue: (V1Type) -> V2Type,
        tx: DBWriteTransaction,
    ) throws {
        try _migrateKey(key, tx: tx) { dataValue in
            // Dates may have been stored as NSDates or NSNumbers; this method handles
            // both representations.
            let isDateValue = V1Type.self == NSDate.self
            let oldTypes = isDateValue ? [V1Type.self, NSNumber.self] : [oldType]
            let oldValue: V1Type
            switch try? NSKeyedUnarchiver.unarchivedObject(ofClasses: oldTypes, from: dataValue) {
            case let _oldValue as V1Type:
                oldValue = _oldValue
            case let numberValue as NSNumber where isDateValue:
                oldValue = NSDate(timeIntervalSince1970: numberValue.doubleValue) as! V1Type
            default:
                // The old KeyValueStore silently ignores malformed values. Do the same here.
                return nil
            }
            return migrateValue(oldValue)
        }
    }

    func migrateString(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSString.self, toNewValue: { $0 as String }, tx: tx)
    }

    func migrateDate(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSDate.self, toNewValue: \.timeIntervalSince1970, tx: tx)
    }

    func migrateUInt(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSNumber.self, toNewValue: { Int64(bitPattern: UInt64($0.uintValue)) }, tx: tx)
    }

    func migrateUInt32(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSNumber.self, toNewValue: { Int64($0.uint32Value) }, tx: tx)
    }

    func migrateInt64(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSNumber.self, toNewValue: { $0.int64Value }, tx: tx)
    }

    func migrateUInt64(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSNumber.self, toNewValue: { Int64(bitPattern: $0.uint64Value) }, tx: tx)
    }

    func migrateBool(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSNumber.self, toNewValue: \.boolValue, tx: tx)
    }

    func migrateDouble(_ key: String, tx: DBWriteTransaction) throws {
        return try migrateKey(key, withValueOfType: NSNumber.self, toNewValue: \.doubleValue, tx: tx)
    }

    private func migrateObject<V1Type>(
        _ key: String,
        unarchiveObject: (Data) throws -> V1Type?,
        toNewValue migrateValue: (V1Type) -> (any DatabaseValueConvertible)?,
        tx: DBWriteTransaction,
    ) throws {
        try _migrateKey(key, tx: tx) {
            let value: V1Type?
            do {
                value = try unarchiveObject($0)
            } catch {
                value = nil
            }
            guard let value else {
                // The old KeyValueStore silently ignores malformed values. Do the same here.
                return nil
            }
            return migrateValue(value)
        }
    }

    func migrateObject(
        _ key: String,
        ofClasses classes: [NSSecureCoding.Type],
        toNewValue migrateValue: (Any) -> (any DatabaseValueConvertible)?,
        tx: DBWriteTransaction,
    ) throws {
        try migrateObject(
            key,
            unarchiveObject: { try NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: $0) },
            toNewValue: migrateValue,
            tx: tx,
        )
    }

    func migrateDictionary<V1Key: NSObject & NSCopying & NSSecureCoding, V1Value: NSObject & NSSecureCoding, V2Type: Encodable>(
        _ key: String,
        keyClass: V1Key.Type,
        objectClass: V1Value.Type,
        toNewValue migrateValue: ([V1Key: V1Value]) -> V2Type,
        tx: DBWriteTransaction,
    ) throws {
        try migrateObject(
            key,
            unarchiveObject: { try NSKeyedUnarchiver.unarchivedDictionary(ofKeyClass: keyClass, objectClass: objectClass, from: $0) },
            toNewValue: { value in
                return failIfThrows {
                    return try JSONEncoder().encode(migrateValue(value))
                }
            },
            tx: tx,
        )
    }

    func migrateStringArray(_ key: String, tx: DBWriteTransaction) throws {
        try migrateObject(
            key,
            unarchiveObject: { try NSKeyedUnarchiver.unarchivedArrayOfObjects(ofClass: NSString.self, from: $0) },
            toNewValue: { value in
                return failIfThrows {
                    return try JSONEncoder().encode(value as [String])
                }
            },
            tx: tx,
        )
    }

    func migrateStringSet(_ key: String, tx: DBWriteTransaction) throws {
        try migrateObject(
            key,
            ofClasses: [NSSet.self, NSString.self],
            toNewValue: { value in
                guard let value = value as? Set<NSString> as Set<String>? else {
                    return nil
                }
                return failIfThrows {
                    return try JSONEncoder().encode(value.sorted())
                }
            },
            tx: tx,
        )
    }
}

// MARK: -

public struct KeyValueStoreDeleter {
    private let db: any DB

    public init(db: any DB) {
        self.db = db
    }

    private static let deprecatedCollections: [String] = [
        "AvatarDefaultColorStorageServiceMigrator",
        "BackupArchiveErrorPresenterImpl",
        "BackupRequestManager",
        "CallLinkAuthCredential",
        "ChangePhoneNumber",
        "ContactsManagerCache.allContacts",
        "ContactsManagerCache.phoneNumberStore",
        "ContactsManagerCache.uniqueIdStore",
        "DeleteForMeInfoSheetCoordinator",
        "DeleteForMeSyncMessageSettingsStoreImpl",
        "EditManager",
        "Emoji+availableStore",
        "Emoji+metadataStore",
        "ForwardMessageViewController",
        "GroupManager.announcementOnlyGroupsCapability",
        "GroupManager.groupsV2Capability",
        "GroupManager.groupsV2MigrationCapability",
        "GroupManager.senderKeyCapability",
        "GroupsV2Impl.groupsFromStorageService_All",
        "IncrementalMessageTSAttachmentMigrator",
        "KeyTransparencyManager",
        "LearnMyOwnPniManagerImpl",
        "LinkAndSyncManagerImpl",
        "MasterKeyOneTimeSyncManager",
        "MessageBackupErrorPresenterImpl",
        "MultiFingerprintVC",
        "OWSChatConnectionWithLibSignalShadowing",
        "OWSOrphanDataCleaner_Collection",
        "OrchestratingSVRImpl",
        "PinnedConversationManager",
        "PniHelloWorldManagerImpl",
        "PreKeyManager",
        "RemoteMegaphoneFetcher",
        "SSKKyberPreKeyStoreACIKeyStore",
        "SSKKyberPreKeyStorePNIKeyStore",
        "SSRecIkmCapStore",
        "SVR🐝AuthCredential",
        "SecureValueRecovery2Impl",
        "StorageServiceUnknownFieldMigrator",
        "TSInteraction_TSAttachmentMigration",
        "TSStorageManagerAppUpgradeNagCollection",
        "TSStorageManagerPNIPreKeyStoreCollection",
        "TSStorageManagerPNISessionStoreCollection",
        "TSStorageManagerPNISignedPreKeyStoreCollection",
        "TSStorageManagerPreKeyStoreCollection",
        "TSStorageManagerSessionStoreCollection",
        "TSStorageManagerSignedPreKeyStoreCollection",
        "UsernameValidation",
        "VersionedProfiles.credentialStore",
        "arePaymentsEnabledForUserStore",
        "groupRefreshStore",
        "kOWS2FAManager_Collection",
        "kOWSKeyBackupService_Keys",
        "kOWSKeyBackupService_Token",
        "kOWSProfileManager_GroupWhitelistCollection",
        "kOWSProfileManager_UserUUIDWhitelistCollection",
        "kOWSProfileManager_UserWhitelistCollection",
        "viewOnceMessages",
        "FlipCameraButton",
    ]

    public func cleanUpDeprecatedCollections() async {
        struct KeyValueTable: TableRecord {
            static let databaseTableName: String = NewKeyValueStore.tableName
        }
        let collections = db.read { tx in
            return failIfThrows {
                let collection = Column(NewKeyValueStore.collectionColumnName)
                return try KeyValueTable.selectDistinct(collection, as: String.self, tx: tx)
            }
        }
        let obsoleteCollections = Set(collections).intersection(Self.deprecatedCollections)
        for obsoleteCollection in obsoleteCollections {
            Logger.info("deleting obsolete key value collection: \(obsoleteCollection)")
            await db.awaitableWrite { tx in
                NewKeyValueStore(collection: obsoleteCollection).removeAll(tx: tx)
            }
        }
    }
}
