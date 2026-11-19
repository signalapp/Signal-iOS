//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit

class CVLoopingPlaybackState {
    private var completedKeys = Set<Attachment.IDType>()

    func hasCompletedLoopingPlayback(_ key: Attachment.IDType) -> Bool {
        AssertIsOnMainThread()
        return completedKeys.contains(key)
    }

    func setHasCompletedLoopingPlayback(_ key: Attachment.IDType) {
        AssertIsOnMainThread()
        completedKeys.insert(key)
    }
}
