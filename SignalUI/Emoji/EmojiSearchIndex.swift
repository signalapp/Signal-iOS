//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import SignalServiceKit

public enum EmojiSearchIndex {
    private static let emojiSearchIndexKVS = KeyValueStore(collection: "EmojiSearchIndexKeyValueStore")
    private static let emojiSearchIndexVersionKey = "emojiSearchIndexVersionKey"
    private static let emojiSearchIndexAvailableLocalizationsKey = "emojiSearchIndexAvailableLocalizationsKey"

    public static func updateManifest() async throws {
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let signalService = SSKEnvironment.shared.signalServiceRef

        let urlSession = signalService.urlSessionForUpdates()
        let response = try await urlSession.performRequest("/dynamic/android/emoji/search/manifest.json", method: .get, maxResponseSize: .max)
        guard response.responseStatusCode == 200 else {
            throw response.asError()
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: response.responseBodyData ?? Data())

        await databaseStorage.awaitableWrite { tx in
            let localVersion = self.emojiSearchIndexKVS.getInt(emojiSearchIndexVersionKey, transaction: tx)
            if manifest.version != localVersion {
                Logger.info("invalidating search index (old version: \(localVersion as Optional), new version: \(manifest.version))")
                self.resetSearchIndex(
                    newVersion: manifest.version,
                    newLocalizations: manifest.languages,
                    tx: tx,
                )
            }
        }

        let localization = self.searchIndexLocalization(
            forLocale: NSLocale.current.identifier,
            manifestLocalizations: manifest.languages,
        )
        if let localization {
            try await self.fetchEmojiSearchIndex(forLocalization: localization, version: manifest.version)
        }
    }

    struct Manifest: Decodable {
        var version: Int
        var languages: [String]
    }

    public static func searchIndexLocalization(forLocale locale: String, manifestLocalizations: [String]) -> String? {
        // We have a specific locale for this
        if manifestLocalizations.contains(locale) {
            return locale
        }

        // Look for a generic top level
        let localizationComponents = locale.components(separatedBy: "_")
        if localizationComponents.count > 1, let firstComponent = localizationComponents.first {
            if manifestLocalizations.contains(firstComponent) {
                return firstComponent
            }
        }

        return nil
    }

    public static func emojiSearchIndex(forLocalization localization: String, tx: DBReadTransaction) -> [String: [String]]? {
        return self.emojiSearchIndexKVS.getObject(
            localization,
            ofClasses: [NSDictionary.self, NSArray.self, NSString.self],
            transaction: tx,
        ) as? [String: [String]]
    }

    private static func resetSearchIndex(
        newVersion: Int,
        newLocalizations: [String],
        tx: DBWriteTransaction,
    ) {
        emojiSearchIndexKVS.removeAll(transaction: tx)
        emojiSearchIndexKVS.setStringArray(newLocalizations, key: self.emojiSearchIndexAvailableLocalizationsKey, transaction: tx)
        emojiSearchIndexKVS.setInt(newVersion, key: self.emojiSearchIndexVersionKey, transaction: tx)
    }

    public static func availableLocalizations(tx: DBReadTransaction) -> [String]? {
        return self.emojiSearchIndexKVS.getStringArray(self.emojiSearchIndexAvailableLocalizationsKey, transaction: tx)
    }

    public static func fetchEmojiSearchIndex(forLocalization localization: String, version: Int) async throws {
        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let signalService = SSKEnvironment.shared.signalServiceRef

        let urlSession = signalService.urlSessionForUpdates()
        let response = try await urlSession.performRequest(
            "/static/android/emoji/search/\(version)/\(localization).json",
            method: .get,
            maxResponseSize: .max,
        )
        guard response.responseStatusCode == 200 else {
            throw response.asError()
        }
        var searchIndex = [String: [String]]()
        for emojiTags in try JSONDecoder().decode([EmojiTags].self, from: response.responseBodyData ?? Data()) {
            searchIndex[emojiTags.emoji] = emojiTags.tags
        }

        await databaseStorage.awaitableWrite { tx in
            self.emojiSearchIndexKVS.setObject(searchIndex as [NSString: [NSString]] as NSDictionary, key: localization, transaction: tx)
        }
    }

    struct EmojiTags: Decodable {
        var emoji: String
        var tags: [String]
    }

    // MARK: - Emoji matching

    // Anchored matches are emoji that have a term that starts with the
    // search text. Unanchored matches are emoji that have a term that
    // contains the search text elsewhere.
    public enum EmojiMatch {
        case exact
        case anchored
        case unanchored
    }

    public static func matchForEmojiTerm(term: String, searchText: String) -> EmojiMatch? {
        if let range = term.range(of: searchText, options: [.caseInsensitive]) {
            if range.lowerBound == term.startIndex {
                if range.upperBound == term.endIndex {
                    return .exact
                }
                return .anchored
            }
            return .unanchored
        }
        return nil
    }
}
