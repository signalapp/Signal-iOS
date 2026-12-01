//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

extension BackupArchive {

    enum Timestamps {
        static func isValid(_ timestamp: UInt64?) -> Bool {
            guard let timestamp else { return true }
            return Timestamp.isValid(timestamp)
        }

        static func setTimestampIfValid<Source, Proto>(
            from source: Source,
            _ sourceKeyPath: KeyPath<Source, UInt64>,
            on proto: inout Proto,
            _ protoKeyPath: WritableKeyPath<Proto, UInt64>,
            allowZero: Bool,
        ) {
            _setTimestampIfValid(
                source[keyPath: sourceKeyPath],
                on: &proto,
                protoKeyPath,
                allowZero: allowZero,
            )
        }

        static func setTimestampIfValid<Source, Proto>(
            from source: Source,
            _ sourceKeyPath: KeyPath<Source, UInt64?>,
            on proto: inout Proto,
            _ protoKeyPath: WritableKeyPath<Proto, UInt64>,
            allowZero: Bool,
        ) {
            _setTimestampIfValid(
                source[keyPath: sourceKeyPath],
                on: &proto,
                protoKeyPath,
                allowZero: allowZero,
            )
        }

        private static func _setTimestampIfValid<Proto>(
            _ timestamp: UInt64?,
            on proto: inout Proto,
            _ protoKeyPath: WritableKeyPath<Proto, UInt64>,
            allowZero: Bool,
        ) {
            guard
                let timestamp,
                isValid(timestamp),
                timestamp > 0 || allowZero
            else {
                return
            }

            proto[keyPath: protoKeyPath] = timestamp
        }
    }
}
