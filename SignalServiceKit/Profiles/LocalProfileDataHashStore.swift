//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

/// Remembers the server's v2 data hash for the local profile, which
/// `setProfile` needs to detect concurrent writes from other devices.
struct LocalProfileDataHashStore {
    private struct StoredValue: Codable {
        let profileKey: ByteArrayCodable<ProfileKey>
        let dataHash: Data
    }

    private static let key = "localProfile"

    private let kvStore = KeyValueStore(collection: "LocalProfileDataHashStore")

    /// Returns nil if the hash wasn't recorded for `profileKey`.
    func dataHash(profileKey: ProfileKey, tx: DBReadTransaction) -> ProfileDataHash? {
        let storedValue: StoredValue?
        do {
            storedValue = try kvStore.fetchJSONAsValue(StoredValue.self, forKey: Self.key, tx: tx)
        } catch {
            owsFailDebug("Couldn't decode the profile data hash: \(error)")
            return nil
        }
        guard let storedValue, storedValue.profileKey.wrappedValue.serialize() == profileKey.serialize() else {
            return nil
        }
        return storedValue.dataHash
    }

    func setDataHash(_ dataHash: ProfileDataHash?, profileKey: ProfileKey, tx: DBWriteTransaction) {
        kvStore.writeValueAsJSON(
            dataHash.map { StoredValue(profileKey: ByteArrayCodable(profileKey), dataHash: $0) },
            forKey: Self.key,
            tx: tx,
        )
    }
}
