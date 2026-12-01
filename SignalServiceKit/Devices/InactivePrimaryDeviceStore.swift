//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public class InactivePrimaryDeviceStore: NSObject {
    private enum StoreKeys {
        static let hasInactivePrimaryDeviceAlert: String = "hasInactivePrimaryDevice"
    }

    private let kvStore: NewKeyValueStore

    override public init() {
        self.kvStore = NewKeyValueStore(collection: "InactivePrimaryDeviceStore")
    }

    public func setValueForInactivePrimaryDeviceAlert(
        value: Bool,
        transaction: DBWriteTransaction,
    ) {
        kvStore.writeValue(
            value,
            forKey: StoreKeys.hasInactivePrimaryDeviceAlert,
            tx: transaction,
        )
    }

    public func valueForInactivePrimaryDeviceAlert(transaction: DBReadTransaction) -> Bool {
        return kvStore.fetchValue(
            Bool.self,
            forKey: StoreKeys.hasInactivePrimaryDeviceAlert,
            tx: transaction,
        ) ?? false
    }
}
