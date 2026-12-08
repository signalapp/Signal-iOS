//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

public struct DeliveryLoopStore {
    private let keyValueStore: NewKeyValueStore

    public enum Collection {
        case entireOperation
        case messageDelivery

        fileprivate var keyValueStoreCollection: String {
            switch self {
            case .entireOperation:
                return "DeliveryLoopEntireOperation"
            case .messageDelivery:
                return "DeliveryLoopMessageDelivery"
            }
        }
    }

    public init(collection: Collection) {
        self.keyValueStore = NewKeyValueStore(collection: collection.keyValueStoreCollection)
    }

    private enum Constants {
        static let counterKey = "counter"
    }

    public func incrementCounter(tx: DBWriteTransaction) {
        keyValueStore.writeValue(fetchCounter(tx: tx) + 1, forKey: Constants.counterKey, tx: tx)
    }

    public func resetCounter(tx: DBWriteTransaction) {
        keyValueStore.removeValue(forKey: Constants.counterKey, tx: tx)
    }

    public func fetchCounter(tx: DBReadTransaction) -> Int64 {
        return keyValueStore.fetchValue(Int64.self, forKey: Constants.counterKey, tx: tx) ?? 0
    }
}
