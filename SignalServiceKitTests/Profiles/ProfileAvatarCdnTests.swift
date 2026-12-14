//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import Testing

@testable import SignalServiceKit

struct ProfileAvatarCdnTests {
    private let cdn = ProfileAvatarCdn(cdn0ServerUrl: "https://cdn.signal.org")

    @Test
    func urlPrefixEndsWithSingleSlash() {
        #expect(cdn.urlPrefix == "https://cdn.signal.org/")
        #expect(ProfileAvatarCdn(cdn0ServerUrl: "https://cdn.signal.org/").urlPrefix == "https://cdn.signal.org/")
    }

    @Test
    func avatarUrlPathForUrl() {
        #expect(cdn.avatarUrlPath(forUrl: "https://cdn.signal.org/profiles/abc") == "profiles/abc")
    }

    @Test(arguments: [
        "https://cdn.signal.org/",
        "https://cdn.signal.org",
        "https://cdn-staging.signal.org/profiles/abc",
        "https://cdn.signal.org.example.com/profiles/abc",
        "http://cdn.signal.org/profiles/abc",
        "profiles/abc",
    ])
    func avatarUrlPathRejectsOtherUrls(avatarUrl: String) {
        #expect(cdn.avatarUrlPath(forUrl: avatarUrl) == nil)
    }

    @Test
    func legacyAvatarUrlPathValue() {
        #expect(cdn.legacyAvatarUrlPathValue(forUrl: "https://cdn.signal.org/profiles/abc") == "profiles/abc")
        #expect(cdn.legacyAvatarUrlPathValue(forUrl: "https://example.com/abc") == "https://example.com/abc")
    }

    @Test
    func avatarUrlForPathOrUrl() {
        #expect(cdn.avatarUrl(forPathOrUrl: "profiles/abc") == "https://cdn.signal.org/profiles/abc")
        #expect(cdn.avatarUrl(forPathOrUrl: "https://example.com/abc") == "https://example.com/abc")
        #expect(cdn.avatarUrl(forPathOrUrl: "") == nil)
    }

    @Test
    func avatarUrlUsesStoredUrlWhenPathAgrees() {
        #expect(cdn.avatarUrl(storedUrl: "https://cdn.signal.org/profiles/abc", storedPath: "profiles/abc") == "https://cdn.signal.org/profiles/abc")
        #expect(cdn.avatarUrl(storedUrl: "https://example.com/abc", storedPath: "https://example.com/abc") == "https://example.com/abc")
    }

    @Test
    func avatarUrlUsesStoredPathChangedByOlderClient() {
        #expect(cdn.avatarUrl(storedUrl: "https://cdn.signal.org/profiles/old", storedPath: "profiles/new") == "https://cdn.signal.org/profiles/new")
        #expect(cdn.avatarUrl(storedUrl: "https://cdn.signal.org/profiles/old", storedPath: "") == nil)
        #expect(cdn.avatarUrl(storedUrl: "https://cdn.signal.org/profiles/old", storedPath: nil) == nil)
    }

    @Test
    func avatarUrlUsesStoredPathWithoutStoredUrl() {
        #expect(cdn.avatarUrl(storedUrl: nil, storedPath: "profiles/old") == "https://cdn.signal.org/profiles/old")
        #expect(cdn.avatarUrl(storedUrl: "", storedPath: "profiles/old") == "https://cdn.signal.org/profiles/old")
        #expect(cdn.avatarUrl(storedUrl: nil, storedPath: nil) == nil)
    }

    @Test(arguments: [
        TSConstantsProduction().textSecureCDN0ServerURL,
        TSConstantsStaging().textSecureCDN0ServerURL,
    ])
    func validationConfigAcceptsEnvironmentCdns(cdn0ServerUrl: String) throws {
        _ = try ProfileAvatarCdn(cdn0ServerUrl: cdn0ServerUrl).makeValidationConfig()
    }
}
