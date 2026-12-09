//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

public class LinkPreviewSettingStore {
    private enum Constants {
        static let areLinkPreviewsEnabledKey = "areLinkPreviewsEnabled"
    }

    private let keyValueStore: NewKeyValueStore

    init(keyValueStore: NewKeyValueStore) {
        self.keyValueStore = keyValueStore
    }

    public func areLinkPreviewsEnabled(tx: DBReadTransaction) -> Bool {
        return keyValueStore.fetchValue(Bool.self, forKey: Constants.areLinkPreviewsEnabledKey, tx: tx) ?? true
    }

    func setAreLinkPreviewsEnabled(_ newValue: Bool, tx: DBWriteTransaction) {
        keyValueStore.writeValue(newValue, forKey: Constants.areLinkPreviewsEnabledKey, tx: tx)
    }

#if TESTABLE_BUILD
    static func mock() -> LinkPreviewSettingStore {
        return LinkPreviewSettingStore(keyValueStore: NewKeyValueStore(collection: "blorp"))
    }
#endif
}
