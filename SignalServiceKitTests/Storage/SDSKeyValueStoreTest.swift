//
// Copyright 2019 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Testing

@testable import SignalServiceKit

struct NewKeyValueStoreTest {
    private let db = InMemoryDB()

    @Test
    func testWriteAndFetch() {
        let store = NewKeyValueStore(collection: "")
        db.write { tx in
            store.writeValue(1, forKey: "A", tx: tx)
            store.writeValue("ABC", forKey: "B", tx: tx)
            store.writeValue(true, forKey: "C", tx: tx)
            store.writeValue(false, forKey: "D", tx: tx)
            store.writeValue(3.5, forKey: "E", tx: tx)
            store.writeValue(-1, forKey: "F", tx: tx)
            store.writeValue(Int64(bitPattern: UInt64.max - 10), forKey: "G", tx: tx)

            #expect(store.fetchValue(Int64.self, forKey: "A", tx: tx) == 1)
            #expect(store.fetchValue(String.self, forKey: "B", tx: tx) == "ABC")
            #expect(store.fetchValue(Bool.self, forKey: "C", tx: tx) == true)
            #expect(store.fetchValue(Bool.self, forKey: "D", tx: tx) == false)
            #expect(store.fetchValue(TimeInterval.self, forKey: "E", tx: tx) == 3.5)
            #expect(store.fetchValue(Int64.self, forKey: "F", tx: tx).map(UInt64.init(bitPattern:)) == UInt64.max)
            #expect(store.fetchValue(Int64.self, forKey: "G", tx: tx).map(UInt64.init(bitPattern:)) == UInt64.max - 10)

            // Booleans and integers are interchangeable
            #expect(store.fetchValue(Bool.self, forKey: "A", tx: tx) == true)
            #expect(store.fetchValue(Int64.self, forKey: "C", tx: tx) == 1)
            #expect(store.fetchValue(Int64.self, forKey: "D", tx: tx) == 0)

            store.writeValue(nil as Data?, forKey: "A", tx: tx)
            store.writeValue(nil as Data?, forKey: "B", tx: tx)
            store.writeValue(nil as Data?, forKey: "C", tx: tx)
            store.writeValue(nil as Data?, forKey: "D", tx: tx)
            store.writeValue(nil as Data?, forKey: "E", tx: tx)

            #expect(store.fetchValue(Int64.self, forKey: "A", tx: tx) == nil)
            #expect(store.fetchValue(String.self, forKey: "B", tx: tx) == nil)
            #expect(store.fetchValue(Bool.self, forKey: "C", tx: tx) == nil)
            #expect(store.fetchValue(Bool.self, forKey: "D", tx: tx) == nil)
            #expect(store.fetchValue(Double.self, forKey: "E", tx: tx) == nil)
        }
    }

    @Test
    func testMigrate() throws {
        let oldStore = NewKeyValueStore(collection: "")
        let newStore = NewKeyValueStore(collection: "")
        let migrator = KeyValueStoreMigrator(collection: "")
        try db.write { tx in
            oldStore.setObject(true as NSNumber, key: "A", transaction: tx)
            oldStore.setObject(123 as Int as NSNumber, key: "B", transaction: tx)
            oldStore.setObject("Hello" as NSString, key: "C", transaction: tx)
            oldStore.setObject(1234567890.5 as TimeInterval as NSNumber, key: "D", transaction: tx)
            oldStore.setObject(Date(timeIntervalSince1970: 1234567890.5) as NSDate, key: "E", transaction: tx)
            oldStore.setObject(UInt32.max as NSNumber, key: "F", transaction: tx)
            oldStore.setObject(UInt64.max as NSNumber, key: "G", transaction: tx)
            oldStore.setObject(["A": true] as [NSString: NSNumber] as NSDictionary, key: "H", transaction: tx)
            oldStore.setObject(["A": "B", "C": "D"] as [NSString: NSString] as NSDictionary, key: "I", transaction: tx)
            oldStore.setObject(["A", "B", "B"] as [NSString] as NSArray, key: "J", transaction: tx)
            oldStore.setObject(Set(["A", "B", "B", "C", "D"]) as Set<NSString> as NSSet, key: "K", transaction: tx)

            try migrator.migrateBool("A", tx: tx)
            try migrator.migrateUInt32("B", tx: tx)
            try migrator.migrateString("C", tx: tx)
            try migrator.migrateDate("D", tx: tx)
            try migrator.migrateDate("E", tx: tx)
            try migrator.migrateUInt32("F", tx: tx)
            try migrator.migrateUInt64("G", tx: tx)
            try migrator.migrateDictionary(
                "H",
                keyClass: NSString.self,
                objectClass: NSNumber.self,
                toNewValue: { ($0 as [String: NSNumber]).mapValues(\.boolValue) },
                tx: tx,
            )
            try migrator.migrateDictionary(
                "I",
                keyClass: NSString.self,
                objectClass: NSString.self,
                toNewValue: { $0 as [String: String] },
                tx: tx,
            )
            try migrator.migrateStringArray("J", tx: tx)
            try migrator.migrateStringSet("K", tx: tx)

            #expect(newStore.fetchValue(Bool.self, forKey: "A", tx: tx) == true)
            #expect(newStore.fetchValue(Int64.self, forKey: "B", tx: tx) == 123)
            #expect(newStore.fetchValue(String.self, forKey: "C", tx: tx) == "Hello")
            #expect(newStore.fetchValue(TimeInterval.self, forKey: "D", tx: tx) == 1234567890.5)
            #expect(newStore.fetchValue(TimeInterval.self, forKey: "E", tx: tx) == 1234567890.5)
            #expect(newStore.fetchValue(Int64.self, forKey: "F", tx: tx) == Int64(UInt32.max))
            #expect(newStore.fetchValue(UInt64.self, forKey: "G", tx: tx) == .max)
            #expect(try newStore.fetchJSONAsValue([String: Bool].self, forKey: "H", tx: tx) == ["A": true])
            #expect(try newStore.fetchJSONAsValue([String: String].self, forKey: "I", tx: tx) == ["A": "B", "C": "D"])
            #expect(try newStore.fetchJSONAsValue([String].self, forKey: "J", tx: tx) == ["A", "B", "B"])
            #expect(try newStore.fetchJSONAsValue([String].self, forKey: "K", tx: tx) == ["A", "B", "C", "D"])
        }
    }

    @Test
    func testMigrateGarbage() throws {
        let oldStore = NewKeyValueStore(collection: "")
        let newStore = NewKeyValueStore(collection: "")
        let migrator = KeyValueStoreMigrator(collection: "")
        try db.write { tx in
            oldStore.writeValue(Data(count: 16), forKey: "A", tx: tx)
            #expect(newStore.fetchValue(Data.self, forKey: "A", tx: tx) != nil)
            try migrator.migrateString("A", tx: tx)
            #expect(newStore.fetchValue(Data.self, forKey: "A", tx: tx) == nil)
        }
    }
}

private extension NewKeyValueStore {
    func setObject<T: NSObject & NSSecureCoding>(
        _ value: T,
        key: String,
        transaction: DBWriteTransaction,
    ) {
        let encodedValue = failIfThrows {
            return try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: true)
        }
        writeValue(encodedValue, forKey: key, tx: transaction)
    }
}
