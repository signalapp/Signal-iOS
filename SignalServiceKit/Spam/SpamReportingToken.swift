//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// This token should be saved when receiving envelopes and provided to the server when reporting
/// spam.
public struct SpamReportingToken: Codable {
    public let rawValue: Data

    public init(rawValue: Data) {
        self.rawValue = rawValue
    }

    /// Creates a spam reporting token.
    ///
    /// Returns `nil` if the data is empty.
    public static func fromProtoValue(_ rawValue: Data) -> Self? {
        if rawValue.isEmpty { return nil }
        return Self(rawValue: rawValue)
    }

    /// Convert this token to a base64-encoded string.
    public func base64EncodedString() -> String { rawValue.base64EncodedString() }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.rawValue)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(Data.self))
    }
}
