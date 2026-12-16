//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit

/// Finds files in a transfer manifest by identifier in constant time.
///
/// A manifest contains one entry per attachment, so there can be tens of
/// thousands of them, and each one is looked up multiple times while receiving.
struct DeviceTransferManifestFileIndex {
    private let filesByIdentifier: [String: DeviceTransferProtoFile]

    init(manifest: DeviceTransferProtoManifest) {
        var filesByIdentifier = Dictionary(
            manifest.files.map { ($0.identifier, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        // These identifiers are reserved for the database files.
        filesByIdentifier[DeviceTransfer.Constants.databaseIdentifier] = manifest.database?.database
        filesByIdentifier[DeviceTransfer.Constants.databaseWALIdentifier] = manifest.database?.wal
        self.filesByIdentifier = filesByIdentifier
    }

    func file(withIdentifier identifier: String) -> DeviceTransferProtoFile? {
        return filesByIdentifier[identifier]
    }
}
