//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

/// A CDN that hosts profile avatars.
///
/// Profiles v2 carry full avatar URLs, while profiles v1 and other legacy
/// fields carry paths relative to CDN0. This converts between the two.
struct ProfileAvatarCdn: Sendable {
    let urlPrefix: String

    init(cdn0ServerUrl: String) {
        self.urlPrefix = cdn0ServerUrl.hasSuffix("/") ? cdn0ServerUrl : cdn0ServerUrl + "/"
    }

    static var cdn0: ProfileAvatarCdn {
        return ProfileAvatarCdn(cdn0ServerUrl: TSConstants.textSecureCDN0ServerURL)
    }

    func makeValidationConfig() throws -> AvatarCdnUrlValidationConfig {
        return try AvatarCdnUrlValidationConfig.fromUrlPrefixes([urlPrefix])
    }

    func avatarUrl(forPath avatarUrlPath: String) -> CdnUrl {
        return urlPrefix + avatarUrlPath
    }

    /// Returns nil if `avatarUrl` isn't on this CDN.
    func avatarUrlPath(forUrl avatarUrl: CdnUrl) -> String? {
        guard avatarUrl.hasPrefix(urlPrefix) else {
            return nil
        }
        let avatarUrlPath = String(avatarUrl.dropFirst(urlPrefix.count))
        return avatarUrlPath.isEmpty ? nil : avatarUrlPath
    }

    /// The value for avatar path fields that predate full URLs: the path relative
    /// to this CDN. A URL that isn't on this CDN is returned unchanged so that
    /// imported values round-trip exactly.
    func legacyAvatarUrlPathValue(forUrl avatarUrl: CdnUrl) -> String {
        return avatarUrlPath(forUrl: avatarUrl) ?? avatarUrl
    }

    /// Accepts either a full URL or a path relative to this CDN.
    func avatarUrl(forPathOrUrl value: String) -> CdnUrl? {
        if value.isEmpty {
            return nil
        }
        if value.hasPrefix("https://") || value.hasPrefix("http://") {
            return value
        }
        return avatarUrl(forPath: value)
    }

    /// Prefers `storedUrl` while `storedPath` still agrees with it. Storage Service
    /// clients that only write paths keep `storedUrl` as an unknown field when they
    /// change or clear `storedPath`, so a disagreeing path is the newer value.
    func avatarUrl(storedUrl: String?, storedPath: String?) -> CdnUrl? {
        if
            let avatarUrl = storedUrl.flatMap({ avatarUrl(forPathOrUrl: $0) }),
            legacyAvatarUrlPathValue(forUrl: avatarUrl) == (storedPath ?? "")
        {
            return avatarUrl
        }
        return storedPath.flatMap { avatarUrl(forPathOrUrl: $0) }
    }
}
