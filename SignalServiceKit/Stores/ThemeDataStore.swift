//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public struct ThemeDataStore {

    public enum Appearance: Int64 {
        case system = 0
        case light = 1
        case dark = 2
    }

    private enum Keys {
        static var currentMode = "ThemeKeyCurrentMode"
        static var legacyThemeEnabled = "ThemeKeyThemeEnabled"
    }

    private let keyValueStore = NewKeyValueStore(collection: "ThemeCollection")
    public init() { }

    public func getCurrentMode(tx: DBReadTransaction) -> Appearance {
        var currentMode: Appearance = .system
        let definedMode = keyValueStore.fetchValue(Int64.self, forKey: Keys.currentMode, tx: tx)
        if let definedMode {
            if let definedMode = Appearance(rawValue: definedMode) {
                currentMode = definedMode
            }
        } else {
            // If the theme has not yet been defined, check if the user ever manually changed
            // themes in a legacy app version. If so, preserve their selection. Otherwise,
            // default to matching the system theme.
            if let isLegacyModeDark = keyValueStore.fetchValue(Bool.self, forKey: Keys.legacyThemeEnabled, tx: tx) {
                currentMode = isLegacyModeDark ? .dark : .light
            }
        }
        return currentMode
    }

    public func setCurrentMode(_ mode: Appearance, tx: DBWriteTransaction) {
        keyValueStore.writeValue(mode.rawValue, forKey: Keys.currentMode, tx: tx)
    }
}
