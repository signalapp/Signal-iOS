//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

public protocol UsernameEducationManager {
    func shouldShowUsernameEducation(tx: DBReadTransaction) -> Bool
    func setShouldShowUsernameEducation(_ shouldShow: Bool, tx: DBWriteTransaction)

    func shouldShowUsernameLinkTooltip(tx: DBReadTransaction) -> Bool
    func setShouldShowUsernameLinkTooltip(_ shouldShow: Bool, tx: DBWriteTransaction)
}

struct UsernameEducationManagerImpl: UsernameEducationManager {
    private enum Constants {
        static let shouldShowUsernameEducationKey: String = "shouldShow"
        static let shouldShowUsernameLinkTooltipKey: String = "shouldShowTooltip"
    }

    private let keyValueStore: NewKeyValueStore

    init() {
        keyValueStore = NewKeyValueStore(collection: "UsernameEducation")
    }

    func shouldShowUsernameEducation(tx: DBReadTransaction) -> Bool {
        return keyValueStore.fetchValue(
            Bool.self,
            forKey: Constants.shouldShowUsernameEducationKey,
            tx: tx,
        ) ?? true
    }

    func setShouldShowUsernameEducation(_ shouldShow: Bool, tx: DBWriteTransaction) {
        keyValueStore.writeValue(
            shouldShow,
            forKey: Constants.shouldShowUsernameEducationKey,
            tx: tx,
        )
    }

    func shouldShowUsernameLinkTooltip(tx: DBReadTransaction) -> Bool {
        return keyValueStore.fetchValue(
            Bool.self,
            forKey: Constants.shouldShowUsernameLinkTooltipKey,
            tx: tx,
        ) ?? true
    }

    func setShouldShowUsernameLinkTooltip(_ shouldShow: Bool, tx: DBWriteTransaction) {
        keyValueStore.writeValue(
            shouldShow,
            forKey: Constants.shouldShowUsernameLinkTooltipKey,
            tx: tx,
        )
    }
}
