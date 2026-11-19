//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

public enum LoopingMediaAutoplay: Equatable {
    /// Outside the conversation view (message details, gallery, full screen, etc.): always play, no limit.
    case unlimited
    /// Conversation view only, sticker and gif autoplay setting is on, we play for `StickerSettingStore.autoplayTimeLimit`.
    case limited
    /// Conversation view, sticker and gif autoplay setting is off: don't autoplay.
    case off

    public var shouldAutoplay: Bool { self != .off }

    public var timeLimit: TimeInterval? {
        self == .limited ? StickerSettingStore.autoplayTimeLimit : nil
    }
}

public class StickerSettingStore {
    public static let autoplayTimeLimit: TimeInterval = 6

    private enum Constants {
        static let isLoopingMediaAutoplayEnabled = "isLoopingMediaAutoplayEnabled"
    }

    private let keyValueStore: NewKeyValueStore

    public init() {
        self.keyValueStore = NewKeyValueStore(collection: "StickerSettingStore")
    }

    public func isLoopingMediaAutoplayEnabled(tx: DBReadTransaction) -> Bool {
        let defaultValue = !UIAccessibility.isReduceMotionEnabled
        return keyValueStore.fetchValue(Bool.self, forKey: Constants.isLoopingMediaAutoplayEnabled, tx: tx) ?? defaultValue
    }

    public func setLoopingMediaAutoplayEnabled(_ newValue: Bool, tx: DBWriteTransaction) {
        keyValueStore.writeValue(newValue, forKey: Constants.isLoopingMediaAutoplayEnabled, tx: tx)
    }
}
