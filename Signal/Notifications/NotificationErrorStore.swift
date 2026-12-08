//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import SignalServiceKit

struct NotificationErrorStore {
    private let keyValueStore: NewKeyValueStore

    init() {
        self.keyValueStore = NewKeyValueStore(collection: "FailedNSELaunches")
    }

    private enum Constants {
        static let mostRecentDateKey = "mostRecentPromptDate"
        static let promptCountKey = "promptCount"
    }

    func canShowPrompt(tx: DBReadTransaction) -> Bool {
        let promptCount = keyValueStore.fetchValue(Int64.self, forKey: Constants.promptCountKey, tx: tx) ?? 0
        let promptBackoff: TimeInterval = {
            switch promptCount {
            case 0:
                return 0
            case 1, 2:
                return 24 * .hour
            case 3:
                return 48 * .hour
            case 4:
                return 72 * .hour
            default:
                return 96 * .hour
            }
        }()
        let mostRecentDate = keyValueStore.fetchValue(Date.self, forKey: Constants.mostRecentDateKey, tx: tx)
        // If we've shown the prompt recently, don't show it again.
        if let mostRecentDate, -mostRecentDate.timeIntervalSinceNow < promptBackoff {
            return false
        }
        return true
    }

    func didShowPrompt(now: Date = Date(), tx: DBWriteTransaction) {
        keyValueStore.writeValue(now, forKey: Constants.mostRecentDateKey, tx: tx)
        keyValueStore.writeValue(
            (keyValueStore.fetchValue(Int64.self, forKey: Constants.promptCountKey, tx: tx) ?? 0) + 1,
            forKey: Constants.promptCountKey,
            tx: tx,
        )
    }
}
