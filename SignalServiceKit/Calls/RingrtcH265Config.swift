//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Utility for deciding whether to offer H.265
public enum RingrtcH265Config {
    public static func enableH265Encode(with remoteConfig: RemoteConfig) -> Bool {
        if DebugFlags.callingOverrideCodecs.get() {
            return DebugFlags.callingEnableH265Encode.get()
        }

        return remoteConfig.ringrtcH265Enabled
    }

    public static func enableH265Decode(with remoteConfig: RemoteConfig) -> Bool {
        if DebugFlags.callingOverrideCodecs.get() {
            return DebugFlags.callingEnableH265Decode.get()
        }

        // always allow receive support
        return true
    }
}
