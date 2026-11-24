//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

/// Describes a message that is being replied to in a draft.
public struct ThreadReplyInfo: Codable, Equatable {
    public let timestamp: UInt64
    @AciUuid public var author: Aci
    public let privateReplyGroupId: Data?

    public init(timestamp: UInt64, author: Aci, privateReplyGroupId: Data? = nil) {
        self.timestamp = timestamp
        self._author = author.codableUuid
        self.privateReplyGroupId = privateReplyGroupId
    }
}
