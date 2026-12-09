//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

public protocol OWSDeviceManager {
    func setHasReceivedSyncMessage(
        lastReceivedAt: Date,
        transaction: DBWriteTransaction,
    )

    func hasReceivedSyncMessage(
        inLastSeconds seconds: UInt,
        transaction: DBReadTransaction,
    ) -> Bool
}

extension OWSDeviceManager {
    func setHasReceivedSyncMessage(transaction: DBWriteTransaction) {
        setHasReceivedSyncMessage(lastReceivedAt: Date(), transaction: transaction)
    }
}

class OWSDeviceManagerImpl: OWSDeviceManager {
    private enum Constants {
        static let lastReceivedSyncMessageKey = "kLastReceivedSyncMessage"
    }

    private let keyValueStore: NewKeyValueStore

    init() {
        self.keyValueStore = NewKeyValueStore(collection: "kTSStorageManager_OWSDeviceCollection")
    }

    // MARK: Has received sync message

    func hasReceivedSyncMessage(inLastSeconds lastSeconds: UInt, transaction tx: DBReadTransaction) -> Bool {
        let lastReceivedSyncMessageAt = keyValueStore.fetchValue(
            Date.self,
            forKey: Constants.lastReceivedSyncMessageKey,
            tx: tx,
        )

        guard let lastReceivedSyncMessageAt else {
            return false
        }

        let timeIntervalSinceLastReceived = fabs(lastReceivedSyncMessageAt.timeIntervalSinceNow)

        return timeIntervalSinceLastReceived < Double(lastSeconds)
    }

    func setHasReceivedSyncMessage(
        lastReceivedAt: Date,
        transaction: DBWriteTransaction,
    ) {
        keyValueStore.writeValue(
            lastReceivedAt,
            forKey: Constants.lastReceivedSyncMessageKey,
            tx: transaction,
        )
    }
}
