//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public enum Timestamp {
    /// The largest millisecond timestamp we accept. Matches limits enforced
    /// in other places, including by ChatService and LibSignal (e.g., Backup
    /// validation).
    public static let maxValue: UInt64 = 8_640_000_000_000_000

    /// Whether `timestamp` is a reasonable millisecond timestamp; i.e.,
    /// is not a value no first-party production client should send.
    ///
    /// - Note: All values that pass also fit in an `Int64`.
    public static func isValid(_ timestamp: UInt64) -> Bool {
        return timestamp <= maxValue
    }
}
